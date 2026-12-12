//! iOS device discovery, backed by the `idevice` crate talking to usbmuxd
//! directly. Replaces shelling out to `idevice_id -l` + `ideviceinfo -u <udid>`.

use chrono::{Local, TimeZone};
use idevice::provider::IdeviceProvider;
use idevice::provider::UsbmuxdProvider;
use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, PeerDevice, RpPairingFile, RpPairingSocket,
    PAIRABLE_HOST_SERVICE_TYPE,
};
use idevice::services::afc::opcode::AfcFopenMode;
use idevice::services::afc::AfcClient;
use idevice::services::crashreportcopymobile::CrashReportCopyMobileClient;
use idevice::services::installation_proxy::InstallationProxyClient;
use idevice::services::lockdown::LockdownClient;
use idevice::services::os_trace_relay::{LogLevel, OsTraceLog, OsTraceRelayClient};
use idevice::services::springboardservices::SpringBoardServicesClient;
use idevice::usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection, UsbmuxdDevice};
use idevice::{IdeviceError, IdeviceService, RsdService};
use mdns_sd::{ServiceDaemon, ServiceInfo};
use plist::Value;
use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver};
use tokio_util::sync::CancellationToken;

use crate::frb_generated::StreamSink;
use crate::ios_wifi_switches::{switch_off, SwitchOff};

/// Label lockdownd records against our session. Shows up in the device's
/// pairing records, so it should name the app rather than the library.
pub(crate) const CLIENT_LABEL: &str = "eagly";

/// A device usbmuxd knows about, before anything has asked lockdownd about it.
///
/// Listing is deliberately separate from describing: enumerating costs one
/// usbmuxd round trip, while describing opens a lockdown session and a TLS
/// handshake per device. The device list is polled, so only the cheap half
/// runs on every tick.
pub struct IosDeviceHandle {
    pub udid: String,
    pub is_network: bool,
}

/// What lockdownd says about one device.
///
/// Every field but `udid`/`status`/`is_network` is optional: a locked or
/// unpaired device answers usbmuxd (so we know it exists) while refusing
/// lockdownd (so we know nothing else about it). Those devices still belong in
/// the list — the UI renders guidance for them off `status`.
pub struct IosDeviceSummary {
    pub udid: String,
    /// `"device"` when lockdownd answered; otherwise `"unpaired"`, `"locked"`
    /// or `"unavailable"`. Matches the strings `DeviceGuidance` switches on.
    pub status: String,
    /// The user-chosen device name, e.g. `"QA iPhone"`.
    pub name: Option<String>,
    /// Marketing name lockdownd reports, e.g. `"iPhone"`. Used as a fallback
    /// when the device has no user-chosen name.
    pub product_name: Option<String>,
    /// Apple's internal model identifier, e.g. `"iPhone14,2"`.
    pub product_type: Option<String>,
    /// Board-level model, e.g. `"D73AP"`. Last-resort fallback when
    /// `product_type` is missing and so cannot be mapped to a marketing name.
    pub hardware_model: Option<String>,
    /// iOS version, e.g. `"17.5.1"`.
    pub product_version: Option<String>,
    pub is_network: bool,
}

/// Errors crossing into Dart. Deliberately a small, closed set keyed to what
/// the UI can act on, rather than a mirror of [`IdeviceError`]'s ~50 variants.
pub enum IosError {
    /// usbmuxd itself is unreachable — on Windows it ships with Apple Mobile
    /// Device Support, so this is the state that drives the install hint.
    UsbmuxdUnavailable,
    DeviceNotFound(String),
    NotPaired(String),
    /// The "Trust This Computer?" prompt is on screen right now.
    PairingDialogPending(String),
    Locked(String),
    Other(String),
}

impl IosError {
    /// Maps onto the legacy status strings the device UI already understands.
    ///
    /// `PairingDialogPending` collapses into `"unpaired"` because that is the
    /// closest existing guidance panel; giving it a panel of its own is a UI
    /// change that belongs with the rest of the device-info work.
    fn status(&self) -> &'static str {
        match self {
            IosError::NotPaired(_) | IosError::PairingDialogPending(_) => "unpaired",
            IosError::Locked(_) => "locked",
            _ => "unavailable",
        }
    }

    /// The sentence to send a stream's listener. A `StreamSink`'s errors reach
    /// Dart as an `AnyhowException` carrying a string, not as an [`IosError`],
    /// so the variant is lost and only this text crosses.
    pub(crate) fn message(&self) -> String {
        match self {
            IosError::UsbmuxdUnavailable => "usbmuxd is not reachable.".to_string(),
            IosError::DeviceNotFound(detail)
            | IosError::NotPaired(detail)
            | IosError::PairingDialogPending(detail)
            | IosError::Locked(detail)
            | IosError::Other(detail) => detail.clone(),
        }
    }
}

impl From<IdeviceError> for IosError {
    fn from(error: IdeviceError) -> Self {
        let detail = error.to_string();
        match error {
            IdeviceError::Usbmuxd(_) => IosError::UsbmuxdUnavailable,
            IdeviceError::DeviceNotFound => IosError::DeviceNotFound(detail),
            IdeviceError::DeviceLocked | IdeviceError::PasswordProtected => {
                IosError::Locked(detail)
            }
            IdeviceError::InvalidHostID
            | IdeviceError::SessionInactive
            | IdeviceError::UserDeniedPairing => IosError::NotPaired(detail),
            IdeviceError::PairingDialogResponsePending => IosError::PairingDialogPending(detail),
            _ => IosError::Other(detail),
        }
    }
}

/// Lists every device usbmuxd knows about, plus wireless devices reached
/// over a remote-pairing tunnel (see [`start_ios_wireless_discovery`]).
///
/// Cheap by design — this is what the discovery poll calls. Only a failure to
/// reach usbmuxd is an error, and only while no tunnel is up; an empty list
/// just means nothing is plugged in.
///
/// One entry per UDID. usbmuxd lists a device once per transport, and a
/// device on USB may also have a tunnel; the USB entry wins either way.
pub async fn list_ios_devices() -> Result<Vec<IosDeviceHandle>, IosError> {
    let wireless = crate::ios_wireless::devices();
    let devices = match connect_usbmuxd().await {
        Ok(mut usbmuxd) => usbmuxd.get_devices().await?,
        // The error drives the "install Apple Mobile Device Support" hint,
        // which is wrong to show while a wireless device is working.
        Err(error) if wireless.is_empty() => return Err(error),
        Err(_) => Vec::new(),
    };

    let mut handles: Vec<IosDeviceHandle> = Vec::new();
    for device in &devices {
        match handles.iter_mut().find(|handle| handle.udid == device.udid) {
            Some(handle) => handle.is_network &= is_network(device),
            None => handles.push(IosDeviceHandle {
                udid: device.udid.clone(),
                is_network: is_network(device),
            }),
        }
    }
    for udid in wireless {
        if !handles.iter().any(|handle| handle.udid == udid) {
            handles.push(IosDeviceHandle {
                udid,
                is_network: true,
            });
        }
    }
    Ok(handles)
}

/// Starts looking for wireless devices paired through
/// [`start_ios_wireless_pairing`], whose records live under `storage_dir`.
///
/// Each paired device that appears on the network gets a tunnel, after which
/// [`list_ios_devices`] lists it and every per-device call here reaches it
/// through the tunnel whenever usbmuxd does not know its UDID. Idempotent.
pub async fn start_ios_wireless_discovery(storage_dir: String) -> Result<(), IosError> {
    // Pairing files saved before they were written owner-only (1.8.2) keep
    // their old mode until rewritten, and a device's record is rewritten
    // only when that device pairs again. Best effort: it never stops discovery.
    let dir = PathBuf::from(&storage_dir);
    let host_files = [HOST_IDENTITY_FILE, HOST_ALT_IRK_FILE];
    let tighten = move || crate::ios_wireless::tighten_pairing_files(&dir, &host_files);
    let _ = tokio::task::spawn_blocking(tighten).await;
    crate::ios_wireless::start(storage_dir).map_err(IosError::Other)
}

/// What [`stop_ios_wifi_connections`] achieved.
pub enum IosWifiStop {
    /// The device reports its Wi-Fi connections off.
    Off,
    /// The change was sent, but the device went away before it could be
    /// asked whether it took. The change itself can cause that.
    Unconfirmed,
    /// Only an Eagly wireless pairing was dropped. The device is not
    /// reachable through usbmuxd, so its own switches are as they were.
    PairingOnly,
}

/// Stops `udid` connecting to this computer over Wi-Fi, keeping its USB
/// trust: the device's Wi-Fi switches go off (for every computer it is paired
/// with, since they live on the device), and an Eagly wireless pairing with
/// it (`storage_dir`'s records, its tunnel) is dropped.
///
/// The switches need the device reachable through usbmuxd, over USB or Wi-Fi.
/// When changing them fails the pairing is kept.
pub async fn stop_ios_wifi_connections(
    udid: String,
    storage_dir: String,
) -> Result<IosWifiStop, IosError> {
    let device = match usbmuxd_device(&udid).await {
        Ok(device) => device,
        Err(error) => {
            return if forget_wireless_pairing(&udid, storage_dir).await? {
                Ok(IosWifiStop::PairingOnly)
            } else {
                Err(error)
            };
        }
    };
    let address = UsbmuxdAddr::from_env_var().unwrap_or_default();
    let route = Route::Usb {
        is_network: is_network(&device),
        provider: device.to_provider(address, CLIENT_LABEL),
    };
    let mut lockdown = route.lockdown().await?;
    let outcome = match switch_off(&mut lockdown).await? {
        SwitchOff::Confirmed => IosWifiStop::Off,
        SwitchOff::Unconfirmed => IosWifiStop::Unconfirmed,
        SwitchOff::Refused(key) => {
            return Err(IosError::Other(format!(
                "The device kept {key} switched on."
            )));
        }
    };
    forget_wireless_pairing(&udid, storage_dir).await?;
    Ok(outcome)
}

/// What [`forget_ios_device`] achieved.
pub enum IosForget {
    /// Everything on this computer that let the device connect is gone.
    Forgotten,
    /// An Eagly wireless pairing was dropped, but usbmuxd could not be
    /// reached, so a pairing record it may hold is as it was.
    PairingOnly,
}

/// Removes `udid`'s trust in this computer so it never connects again until
/// someone plugs it in and taps "Trust": an Eagly wireless pairing with it is
/// dropped, the device is told to forget this computer when it can be
/// reached, and usbmuxd's pairing record for it is deleted.
///
/// The pairing record is usbmuxd's, shared with Xcode and Finder, so they lose
/// the device too. Deleting it is what stops the reconnecting, and it works
/// with the device out of reach; telling the device is best effort.
///
/// An error from usbmuxd leaves an Eagly pairing dropped; trying again picks
/// up from there.
pub async fn forget_ios_device(udid: String, storage_dir: String) -> Result<IosForget, IosError> {
    let forgot_wireless = forget_wireless_pairing(&udid, storage_dir).await?;
    let mut usbmuxd = match connect_usbmuxd().await {
        Ok(usbmuxd) => usbmuxd,
        Err(_) if forgot_wireless => return Ok(IosForget::PairingOnly),
        Err(error) => return Err(error),
    };
    let record = match usbmuxd.get_pair_record(&udid).await {
        Ok(record) => record,
        Err(error) if !is_missing_pair_record(&error) => return Err(error.into()),
        Err(_) if forgot_wireless => return Ok(IosForget::Forgotten),
        Err(_) => {
            return Err(IosError::NotPaired(format!(
                "This computer has no pairing record for {udid}."
            )))
        }
    };

    // Before the record goes, while it still names this computer.
    if let Ok(device) = usbmuxd_device(&udid).await {
        let address = UsbmuxdAddr::from_env_var().unwrap_or_default();
        let provider = device.to_provider(address, CLIENT_LABEL);
        let unpaired = match LockdownClient::connect(&provider).await {
            Ok(mut lockdown) => lockdown.unpair(record.host_id.clone()).await,
            Err(error) => Err(error),
        };
        if let Err(error) = unpaired {
            eprintln!("[ios] {udid} did not take the unpair request: {error}");
        }
    }

    connect_usbmuxd().await?.delete_pair_record(&udid).await?;
    Ok(IosForget::Forgotten)
}

/// Whether usbmuxd answered that it has no such pairing record, as opposed to
/// not answering or sending one that cannot be read. The crate drops the
/// result code and reports an answer without a record this way.
fn is_missing_pair_record(error: &IdeviceError) -> bool {
    matches!(error, IdeviceError::UnexpectedResponse(_))
}

/// Drops any Eagly wireless pairing with `udid`; whether there was one. An
/// error means it is still there and would reconnect.
async fn forget_wireless_pairing(udid: &str, storage_dir: String) -> Result<bool, IosError> {
    let udid = udid.to_string();
    tokio::task::spawn_blocking(move || crate::ios_wireless::forget(Path::new(&storage_dir), &udid))
        .await
        .map_err(|error| IosError::Other(error.to_string()))?
        .map_err(IosError::Other)
}

/// Describes one device, opening a lockdown session to do it.
///
/// A device that refuses lockdownd is not an error: it comes back with the
/// status explaining why and no other fields. Callers list first and describe
/// only what they do not already know — one locked iPhone must never empty
/// the device list.
pub async fn describe_ios_device(udid: String) -> Result<IosDeviceSummary, IosError> {
    let route = route_for(&udid).await?;
    let is_network = route.is_network();

    Ok(describe(&udid, route)
        .await
        .unwrap_or_else(|error| IosDeviceSummary {
            udid,
            status: error.status().to_string(),
            name: None,
            product_name: None,
            product_type: None,
            hardware_model: None,
            product_version: None,
            is_network,
        }))
}

/// Opens the muxer socket.
///
/// Any failure here means usbmuxd is not running, which arrives as
/// `IdeviceError::Socket` rather than `IdeviceError::Usbmuxd` — the latter is
/// reserved for protocol errors on an established connection.
pub(crate) async fn connect_usbmuxd() -> Result<UsbmuxdConnection, IosError> {
    UsbmuxdConnection::default()
        .await
        .map_err(|_| IosError::UsbmuxdUnavailable)
}

/// The lockdownd domains the device-home screen reads.
///
/// Values are flattened to strings the way `ideviceinfo` prints them, because
/// the Dart side already parses that shape (`int.tryParse`, `== 'true'`) and
/// that parsing is shared with the libimobiledevice backend.
pub struct IosDeviceDomains {
    /// The root domain: DeviceName, ProductVersion, BuildVersion, SerialNumber,
    /// CPUArchitecture, SIMStatus, TimeZone.
    pub root: HashMap<String, String>,
    /// `com.apple.mobile.battery`.
    pub battery: HashMap<String, String>,
    /// `com.apple.disk_usage`.
    pub disk_usage: HashMap<String, String>,
    /// `com.apple.international`.
    pub international: HashMap<String, String>,
}

/// Reads every domain the device-home screen needs, over **one** lockdown
/// session. The CLI path had to spawn `ideviceinfo` four times, each paying its
/// own process start, connect and TLS handshake.
pub async fn read_ios_device_domains(udid: String) -> Result<IosDeviceDomains, IosError> {
    let mut lockdown = route_for(&udid).await?.lockdown().await?;

    Ok(IosDeviceDomains {
        root: domain(&mut lockdown, None).await?,
        battery: domain(&mut lockdown, Some("com.apple.mobile.battery")).await?,
        disk_usage: domain(&mut lockdown, Some("com.apple.disk_usage")).await?,
        international: domain(&mut lockdown, Some("com.apple.international")).await?,
    })
}

/// Reads one domain, flattened. A domain the device refuses is returned empty
/// rather than failing the read: which domains exist varies by iOS version, and
/// a missing battery reading should not blank out the identity card.
async fn domain(
    lockdown: &mut LockdownClient,
    domain: Option<&str>,
) -> Result<HashMap<String, String>, IosError> {
    match lockdown.get_value(None, domain).await {
        Ok(values) => Ok(flatten(&values)),
        Err(IdeviceError::GetProhibited) | Err(IdeviceError::UnknownErrorType(_)) => {
            Ok(HashMap::new())
        }
        Err(error) => Err(error.into()),
    }
}

/// Flattens a lockdownd dictionary into the text form `ideviceinfo` prints.
///
/// Scalars only — nothing above consumes the nested arrays and dictionaries,
/// and inventing a text form for them would be guessing at a format no caller
/// has agreed to.
fn flatten(values: &Value) -> HashMap<String, String> {
    let Some(dictionary) = values.as_dictionary() else {
        return HashMap::new();
    };

    dictionary
        .iter()
        .filter_map(|(key, value)| {
            let text = match value {
                Value::String(text) => text.clone(),
                Value::Integer(number) => number.to_string(),
                Value::Boolean(flag) => flag.to_string(),
                Value::Real(number) => number.to_string(),
                // Arrays, dictionaries, dates and blobs: nothing above
                // consumes them, and inventing a text form would be guessing.
                _ => return None,
            };
            Some((key.to_string(), text))
        })
        .collect()
}

/// Reads the lockdownd values for one device. Private, so flutter_rust_bridge
/// leaves it alone and `?` stays usable for the fallible half of the listing.
async fn describe(udid: &str, route: Route) -> Result<IosDeviceSummary, IosError> {
    let is_network = route.is_network();
    let mut lockdown = route.lockdown().await?;

    // `None` key means the whole root domain in one round trip, which is all
    // discovery needs. Per-domain queries (battery, storage) come later.
    let values = lockdown.get_value(None, None).await?;

    Ok(IosDeviceSummary {
        udid: udid.to_string(),
        status: "device".to_string(),
        name: string_value(&values, "DeviceName"),
        product_name: string_value(&values, "ProductName"),
        product_type: string_value(&values, "ProductType"),
        hardware_model: string_value(&values, "HardwareModel"),
        product_version: string_value(&values, "ProductVersion"),
        is_network,
    })
}

fn is_network(device: &UsbmuxdDevice) -> bool {
    matches!(device.connection_type, Connection::Network(_))
}

/// Reads one string out of a lockdownd domain dictionary. A missing key is
/// normal — domains vary by iOS version and lock state — so this never errors.
fn string_value(values: &Value, key: &str) -> Option<String> {
    values
        .as_dictionary()
        .and_then(|dictionary| dictionary.get(key))
        .and_then(Value::as_string)
        .map(str::to_string)
}

/// Cancellation tokens for the live syslog streams, keyed by a **caller-supplied
/// stream id**.
///
/// Not keyed by UDID, deliberately. Eagly opens one log stream per tab and
/// several tabs may watch the same device, so a UDID-keyed registry would let
/// closing one tab tear down another's stream.
///
/// A handle returned to Dart would be tidier, but flutter_rust_bridge turns any
/// function taking a `StreamSink` into a Dart `Stream` and discards its return
/// value — `Result<(), E>` is the only shape it supports here. Worse, the
/// generated Dart calls it `unawaited`, so an `Err` returned here is never
/// seen by the stream's listener and lands in `PlatformDispatcher.onError` as
/// an unhandled crash (Sentry FLUTTER-6W). So a stream function reports a
/// failure with `sink.add_error(error.message())` and returns `Ok(())`.
static SYSLOG_SESSIONS: LazyLock<Mutex<HashMap<String, CancellationToken>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Streams the device's logs until [`stop_ios_syslog`] is called with the
/// same `session_id`, the device goes away, or Dart drops the stream.
///
/// Backed by `os_trace_relay` (`OsTraceRelayClient`), the same service
/// `idevicesyslog` reads: unlike the legacy `syslog_relay` it carries Info and
/// Debug messages, sub-second timestamps, and a clean process name instead of
/// the device hostname. Each record is formatted into the text line the shared
/// [`IosSyslogParser`] expects (see [`format_os_trace_log`]); a whole message
/// may span lines, and Dart splits records with `parseLogRecords` rather than
/// the CLI's line-by-line `parseLogLines`.
///
/// Records are sent in batches, in order (see [`forward_in_batches`]): a busy
/// iPhone logs thousands of records a second, and one bridge message per
/// record kept the app's main thread busy enough to hang it (Sentry
/// FLUTTER-AR).
///
/// Connecting happens before the stream starts, so a device that refuses the
/// service sends the stream an error the caller can show — the CLI path could
/// only infer that from stderr after an empty stream.
pub async fn start_ios_syslog(
    sink: StreamSink<Vec<String>>,
    udid: String,
    session_id: String,
) -> Result<(), IosError> {
    // Claimed before connecting, which takes a while: a stop that lands in the
    // meantime has to find a token to cancel rather than a missing entry.
    let token = claim_syslog_session(&session_id);
    let connected = async {
        Ok::<_, IosError>(
            route_for(&udid)
                .await?
                .connect::<OsTraceRelayClient>()
                .await?
                .start_trace(None)
                .await?,
        )
    }
    .await;
    let mut receiver = match connected {
        Ok(receiver) => receiver,
        Err(error) => {
            forget_syslog_session(&session_id);
            // Into the sink, not `Err`: see `SYSLOG_SESSIONS`. Fails only if
            // Dart has already dropped the stream, when nobody is listening.
            let _ = sink.add_error(error.message());
            return Ok(());
        }
    };
    if token.is_cancelled() {
        forget_syslog_session(&session_id);
        return Ok(());
    }

    tokio::spawn(async move {
        // Two halves joined by a channel: the reader is the only thing that
        // polls the relay client, and the sender batches what it reads. A
        // batch timer can't share a `select!` with `receiver.next()`, because
        // a timer firing mid-read would drop a half-read packet.
        let (records, batches) = unbounded_channel();
        // Stops the reader when the sender ends first (Dart dropped the
        // stream). A stop from Dart reaches both through the parent token.
        let reader_token = token.child_token();
        let reader = tokio::spawn({
            let reader_token = reader_token.clone();
            async move {
                loop {
                    tokio::select! {
                        // Biased so a pending stop wins over a line that arrived in
                        // the same poll: closing a tab should not emit one more line.
                        //
                        // Cancelling here drops an in-flight `next()`, which is only
                        // safe because we never poll the client again — we break out
                        // and drop it. Do not restructure this into a loop that keeps
                        // reading after a cancelled branch.
                        biased;
                        _ = reader_token.cancelled() => break,
                        log = receiver.next() => {
                            match log {
                                // `send` fails once the sender has ended.
                                Ok(log) => if records.send(format_os_trace_log(&log)).is_err() { break },
                                // One record the crate can't decode (an unmapped level
                                // byte, say) is reported only after its whole packet is
                                // read, so the next one is still in frame: skip it
                                // rather than end the user's stream over it.
                                Err(error) if is_skippable_record_error(&error) => continue,
                                // Includes the device going away mid-stream; Dart sees
                                // end-of-stream, same as the CLI backend's EOF.
                                Err(_) => break,
                            }
                        }
                    }
                }
            }
        });
        // `add` fails once Dart has dropped the stream, which is the other
        // way this task legitimately ends.
        forward_in_batches(
            batches,
            &token,
            SYSLOG_BATCH_WINDOW,
            SYSLOG_BATCH_MAX,
            |batch| sink.add(batch).is_ok(),
        )
        .await;
        reader_token.cancel();
        let _ = reader.await;
        // However the loop ended, the entry is dead — drop it so the registry
        // does not grow for the life of the process.
        forget_syslog_session(&session_id);
    });

    Ok(())
}

/// How long a syslog batch stays open after its first record. Dart's log view
/// only flushes every 300 ms, so this adds no visible latency.
const SYSLOG_BATCH_WINDOW: Duration = Duration::from_millis(50);

/// The most records in one syslog batch; a full batch goes out at once.
const SYSLOG_BATCH_MAX: usize = 1000;

/// Hands what arrives on `records` to `send` in order, in batches: a batch
/// opens with the first record to arrive and goes out `window` later, or as
/// soon as it holds `max` records. Ends when `send` returns false, when `stop`
/// is cancelled (dropping the open batch, so a stopped stream emits nothing
/// more), or when `records` closes (after sending what is left).
///
/// Not part of the Dart API: flutter_rust_bridge only scans `pub` items.
async fn forward_in_batches<T>(
    mut records: UnboundedReceiver<T>,
    stop: &CancellationToken,
    window: Duration,
    max: usize,
    mut send: impl FnMut(Vec<T>) -> bool,
) {
    let mut batch = Vec::new();
    loop {
        tokio::select! {
            biased;
            _ = stop.cancelled() => return,
            // 0 only once the channel is closed and empty.
            received = records.recv_many(&mut batch, max) => if received == 0 { return },
        }
        let deadline = tokio::time::Instant::now() + window;
        while batch.len() < max {
            let room = max - batch.len();
            tokio::select! {
                biased;
                _ = stop.cancelled() => return,
                _ = tokio::time::sleep_until(deadline) => break,
                received = records.recv_many(&mut batch, room) => {
                    if received == 0 {
                        send(std::mem::take(&mut batch));
                        return;
                    }
                }
            }
        }
        if !send(std::mem::take(&mut batch)) {
            return;
        }
    }
}

/// Renders one `os_trace_relay` record into the text line [`IosSyslogParser`]
/// parses: what `idevicesyslog` prints, plus the emitting thread's ID after
/// the pid, as NSLog writes it:
///
/// ```text
/// <Mon> <DD> <HH:MM:SS>.<microseconds> <process>(<image>)[<pid>:<tid>] <Level>: <message>
/// ```
///
/// `<process>` is the basename of the emitting process's main executable and
/// `<image>` the basename of the image that held the call site; the image is
/// dropped when it equals the process, exactly as `idevicesyslog` does. The
/// message may contain newlines — `parseLogRecords` on the Dart side splits
/// them into the same entry's continuation lines.
fn format_os_trace_log(log: &OsTraceLog) -> String {
    // The crate builds `timestamp` with `DateTime::from_timestamp(seconds,
    // microseconds).naive_local()`. That is a `DateTime<Utc>`, so the naive
    // value is the UTC wall clock; `idevicesyslog` prints host-local time, and
    // so must we — the Dart parser reads the text as local.
    let local = Local.from_utc_datetime(&log.timestamp);
    // It also passes microseconds where nanoseconds belong, so the sub-second
    // field holds the raw microsecond count: read it back as microseconds.
    // Both quirks are still there in idevice =0.1.68; recheck them when bumping it.
    let micros = log.timestamp.and_utc().timestamp_subsec_nanos();

    let process = basename(&log.filename);
    let image = basename(&log.image_name);
    let label = if image.is_empty() || image == process {
        process.to_string()
    } else {
        format!("{process}({image})")
    };

    let level = match log.level {
        LogLevel::Notice => "Notice",
        LogLevel::Info => "Info",
        LogLevel::Debug => "Debug",
        LogLevel::Error => "Error",
        LogLevel::Fault => "Fault",
    };

    format!(
        "{}.{micros:06} {label}[{}:{}] <{level}>: {}",
        local.format("%b %e %H:%M:%S"),
        log.pid,
        log.thread_id,
        log.message,
    )
}

/// Whether `OsTraceRelayReceiver::next` failed on one record's contents rather
/// than on the connection. In idevice 0.1.68 every decode failure is an
/// `UnexpectedResponse` raised after the packet has been read in full — except
/// a missing `0x02` lead byte, which means the stream is out of frame and
/// every later read would be garbage. I/O errors, EOF included, are never
/// skippable.
fn is_skippable_record_error(error: &IdeviceError) -> bool {
    matches!(
        error,
        IdeviceError::UnexpectedResponse(detail) if !detail.contains("leading byte")
    )
}

/// The final path component, for the `/usr/libexec/cloudd`-style paths the
/// relay reports. A name without a slash is returned unchanged.
fn basename(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

/// Stops the stream started under `session_id`. Idempotent.
///
/// Bridge calls run concurrently, so this can overtake the
/// [`start_ios_syslog`] it follows. With nothing registered yet it leaves a
/// cancelled token behind for that start to claim and give up on — which is
/// also why Dart only calls this for a stream that has not already ended: a
/// stop with no start to follow would leave that token behind for good.
pub async fn stop_ios_syslog(session_id: String) {
    SYSLOG_SESSIONS
        .lock()
        .expect("syslog session registry poisoned")
        .entry(session_id)
        .or_default()
        .cancel();
}

/// The token for `session_id`: a fresh one, or the cancelled one a stop that
/// arrived first left behind.
fn claim_syslog_session(session_id: &str) -> CancellationToken {
    SYSLOG_SESSIONS
        .lock()
        .expect("syslog session registry poisoned")
        .entry(session_id.to_string())
        .or_default()
        .clone()
}

fn forget_syslog_session(session_id: &str) {
    SYSLOG_SESSIONS
        .lock()
        .expect("syslog session registry poisoned")
        .remove(session_id);
}

// ── Wireless (remote) pairing ────────────────────────────────────────────

/// One progress event from an in-flight iOS wireless pairing.
///
/// `kind` is `"listening"`, `"pin"`, `"paired"` or `"error"`; the remaining
/// fields are populated per kind so Dart can render each stage without a
/// separate event type.
pub struct IosWirelessPairEvent {
    /// `"listening"`, `"pin"`, `"paired"` or `"error"`.
    pub kind: String,
    /// The 6-digit setup code to show the user, present on `"pin"`.
    pub pin: Option<String>,
    pub device_name: Option<String>,
    pub device_model: Option<String>,
    pub device_udid: Option<String>,
    pub message: Option<String>,
}

/// Cancellation tokens for in-flight wireless pairings, keyed by the same
/// caller-supplied session-id pattern as [`SYSLOG_SESSIONS`].
static PAIRING_SESSIONS: LazyLock<Mutex<HashMap<String, CancellationToken>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Files under `storage_dir` that persist this host's remote-pairing identity.
const HOST_IDENTITY_FILE: &str = "remote_pairing_host.plist";
const HOST_ALT_IRK_FILE: &str = "remote_pairing_host_alt_irk";

/// Starts the iOS 27+ "pairable host" flow: advertise ourselves over mDNS
/// (`_remotepairing-pairable-host._tcp`) and pair a device that connects to us.
///
/// This is the iOS counterpart to wireless ADB pairing — the *device* browses
/// for hosts and drives the rppairing conversation, and we show the user the
/// 6-digit setup code produced mid-handshake. The stream emits an
/// [`IosWirelessPairEvent`] per stage; [`stop_ios_wireless_pairing`] cancels by
/// `session_id` at any stage, including after a device has connected.
///
/// `storage_dir` is where the host identity (signing keys + mDNS identity) is
/// persisted, so an already-paired device recognises this host again across
/// launches, and where each paired device's record is kept (see
/// `ios_wireless::persist_device_record`).
pub async fn start_ios_wireless_pairing(
    sink: StreamSink<IosWirelessPairEvent>,
    host_name: String,
    host_model: String,
    port: u16,
    storage_dir: String,
    session_id: String,
) -> Result<(), IosError> {
    // Registered before any setup, so a stop that lands while we are still
    // binding or advertising is not lost: Dart can call stop the moment the
    // user leaves the pane, and nothing orders that after this function.
    let token = CancellationToken::new();
    register_pairing_session(&session_id, token.clone());

    let setup = advertise_pairable_host(&host_name, &host_model, port, &storage_dir).await;
    let Advertised {
        listener,
        mdns,
        mut pairing_file,
        host_info,
    } = match setup {
        Ok(advertised) => advertised,
        Err(error) => {
            forget_pairing_session(&session_id);
            return Err(error);
        }
    };

    let _ = sink.add(pair_event("listening"));

    tokio::spawn(async move {
        // Cancellation covers the whole conversation, not just the wait for a
        // connection: a device can connect and then sit on the PIN screen
        // forever, and leaving the pane must still end the session.
        let outcome = tokio::select! {
            biased;
            _ = token.cancelled() => None,
            result = pair_one_device(listener, host_info, &mut pairing_file, &sink) => Some(result),
        };

        // Advertise until the pairing ends, as the crate's reference `pair_host`
        // tool does. Only one connection is ever accepted, so a second device
        // cannot take over the session meanwhile.
        let _ = mdns.shutdown();

        match outcome {
            // Stopped from Dart, which has already dropped the stream.
            None => {}
            Some(Ok(peer)) => {
                // Without its record the device is never reconnected, so a
                // failed save is a failed pairing, not a paired device. Saved
                // off the async workers, since the write ends in an fsync.
                let saved = tokio::task::spawn_blocking(move || {
                    crate::ios_wireless::persist_device_record(&storage_dir, &peer, &pairing_file)
                        .map(|()| peer)
                })
                .await
                .unwrap_or_else(|error| Err(error.to_string()));
                let event = match saved {
                    Ok(peer) => IosWirelessPairEvent {
                        device_name: Some(peer.name),
                        device_model: Some(peer.model),
                        device_udid: Some(peer.remotepairing_udid),
                        ..pair_event("paired")
                    },
                    Err(error) => IosWirelessPairEvent {
                        message: Some(format!(
                            "Paired, but the pairing could not be saved: {error}"
                        )),
                        ..pair_event("error")
                    },
                };
                let _ = sink.add(event);
            }
            Some(Err(message)) => {
                let _ = sink.add(IosWirelessPairEvent {
                    message: Some(message),
                    ..pair_event("error")
                });
            }
        }

        forget_pairing_session(&session_id);
    });

    Ok(())
}

/// Everything a pairing session needs once this host is discoverable.
struct Advertised {
    listener: TcpListener,
    mdns: ServiceDaemon,
    pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
}

/// Binds the pairing listener and advertises it as a pairable host.
async fn advertise_pairable_host(
    host_name: &str,
    host_model: &str,
    port: u16,
    storage_dir: &str,
) -> Result<Advertised, IosError> {
    let listener = TcpListener::bind((Ipv4Addr::UNSPECIFIED, port))
        .await
        .map_err(|error| IosError::Other(format!("failed to bind pairing listener: {error}")))?;
    let port = listener
        .local_addr()
        .map(|address| address.port())
        .map_err(|error| IosError::Other(format!("failed to read pairing port: {error}")))?;

    let HostIdentity {
        pairing_file,
        alt_irk,
    } = host_identity(storage_dir, host_name, host_model).await?;
    let host_info = PairableHostInfo {
        name: host_name.to_string(),
        model: host_model.to_string(),
        alt_irk,
        ..Default::default()
    };

    let mdns = ServiceDaemon::new()
        .map_err(|error| IosError::Other(format!("failed to start mDNS daemon: {error}")))?;
    // Raises the hostname length limit so the generated `.local.` name fits.
    let _ = mdns.set_service_name_len_max(30);

    let service_identifier = pairing_file.identifier.clone();
    let txt = host_info.mdns_txt_records(&service_identifier);
    let properties: Vec<(&str, &str)> = txt
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect();
    let hostname = mdns_hostname(&service_identifier);
    let registered = ServiceInfo::new(
        PAIRABLE_HOST_SERVICE_TYPE,
        &service_identifier,
        &hostname,
        "",
        port,
        &properties[..],
    )
    .map_err(|error| IosError::Other(format!("failed to build mDNS service: {error}")))
    .and_then(|service_info| {
        mdns.register(service_info.enable_addr_auto())
            .map_err(|error| IosError::Other(format!("failed to advertise mDNS service: {error}")))
    });
    if let Err(error) = registered {
        // The daemon runs on its own thread until told to exit.
        let _ = mdns.shutdown();
        return Err(error);
    }

    Ok(Advertised {
        listener,
        mdns,
        pairing_file,
        host_info,
    })
}

/// The `.local.` name the pairing service is advertised under: `eagly-` and
/// the first 8 alphanumerics of the identifier. The identifier is read back
/// from a file, so it is not trusted to be a UUID — slicing it by bytes
/// panicked on one shorter than 8 bytes or with a multi-byte character there.
fn mdns_hostname(identifier: &str) -> String {
    let short: String = identifier
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .take(8)
        .collect();
    let short = if short.is_empty() {
        "host"
    } else {
        short.as_str()
    };
    format!("eagly-{short}.local.")
}

/// Waits for one device to connect and runs the rppairing pair-setup with it,
/// emitting the setup code on `sink` when it is generated.
async fn pair_one_device(
    listener: TcpListener,
    host_info: PairableHostInfo,
    pairing_file: &mut RpPairingFile,
    sink: &StreamSink<IosWirelessPairEvent>,
) -> Result<PeerDevice, String> {
    let (stream, _) = listener
        .accept()
        .await
        .map_err(|error| format!("listening for the device failed: {error}"))?;

    let socket = RpPairingSocket::new_device(stream);
    let mut host = PairableHost::new(socket, host_info);

    host.accept(pairing_file, |pin| {
        let event = IosWirelessPairEvent {
            pin: Some(pin),
            ..pair_event("pin")
        };
        async move {
            let _ = sink.add(event);
        }
    })
    .await
    .map_err(|error| error.to_string())
}

/// An event of `kind` with every optional field empty.
fn pair_event(kind: &str) -> IosWirelessPairEvent {
    IosWirelessPairEvent {
        kind: kind.to_string(),
        pin: None,
        device_name: None,
        device_model: None,
        device_udid: None,
        message: None,
    }
}

/// Stops the pairing started under `session_id`. Idempotent, and a no-op for a
/// pairing that already ended on its own.
pub async fn stop_ios_wireless_pairing(session_id: String) {
    let token = PAIRING_SESSIONS
        .lock()
        .expect("pairing session registry poisoned")
        .remove(&session_id);

    if let Some(token) = token {
        token.cancel();
    }
}

fn register_pairing_session(session_id: &str, token: CancellationToken) {
    PAIRING_SESSIONS
        .lock()
        .expect("pairing session registry poisoned")
        .insert(session_id.to_string(), token);
}

fn forget_pairing_session(session_id: &str) {
    PAIRING_SESSIONS
        .lock()
        .expect("pairing session registry poisoned")
        .remove(session_id);
}

/// The host's remote-pairing identity: our signing keypair/identifier plus the
/// 16-byte mDNS identity key (`alt_irk`) a paired device uses to recognise us.
struct HostIdentity {
    pairing_file: RpPairingFile,
    alt_irk: [u8; 16],
}

/// [`load_or_create_host_identity`] on the blocking pool, off the async
/// workers: saving the identity ends in an fsync per file.
async fn host_identity(dir: &str, name: &str, model: &str) -> Result<HostIdentity, IosError> {
    let (dir, name, model) = (dir.to_owned(), name.to_owned(), model.to_owned());
    let load = move || load_or_create_host_identity(&dir, &name, &model);
    tokio::task::spawn_blocking(load)
        .await
        .map_err(|error| IosError::Other(format!("failed to load the host identity: {error}")))?
}

/// Loads the host identity from `storage_dir`, generating and persisting a
/// fresh one on first run.
fn load_or_create_host_identity(
    storage_dir: &str,
    name: &str,
    model: &str,
) -> Result<HostIdentity, IosError> {
    let dir = PathBuf::from(storage_dir);
    let pairing_path = dir.join(HOST_IDENTITY_FILE);
    let irk_path = dir.join(HOST_ALT_IRK_FILE);

    let mut pairing_file =
        read_host_identity_file(&pairing_path, |bytes| RpPairingFile::from_bytes(bytes).ok())?
            .unwrap_or_else(|| RpPairingFile::generate(name));
    // The host file is ours alone; a device's altIRK belongs in its own record.
    pairing_file.alt_irk = None;

    let alt_irk = read_host_identity_file(&irk_path, |bytes| <[u8; 16]>::try_from(bytes).ok())?
        .unwrap_or_else(|| PairableHostInfo::generate(name, model).alt_irk);

    persist_host_identity(storage_dir, &pairing_file, alt_irk)?;

    Ok(HostIdentity {
        pairing_file,
        alt_irk,
    })
}

/// Reads one host identity file: `None` when there is none yet, or when it
/// does not `parse` — then it is set aside as `<name>.corrupt` and traced, so
/// the fresh identity that replaces it is not a silent swap. Any other read
/// error is returned rather than treated as missing, because overwriting a
/// file we merely failed to read would throw away a good identity.
fn read_host_identity_file<T>(
    path: &Path,
    parse: impl FnOnce(&[u8]) -> Option<T>,
) -> Result<Option<T>, IosError> {
    let bytes = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(IosError::Other(format!(
                "failed to read {}: {error}",
                path.display()
            )))
        }
    };
    if let Some(value) = parse(&bytes) {
        return Ok(Some(value));
    }

    let mut aside = path.as_os_str().to_owned();
    aside.push(".corrupt");
    let aside = PathBuf::from(aside);
    let moved = std::fs::rename(path, &aside);
    eprintln!(
        "[ios_wireless] {} is unreadable, so this host gets a new identity; {}",
        path.display(),
        match moved {
            Ok(()) => format!("the old file is kept as {}", aside.display()),
            Err(error) => format!("setting it aside failed: {error}"),
        }
    );
    Ok(None)
}

/// Writes the host identity files, so an already-paired device keeps
/// recognising this host across launches. Owner-only: they hold our private
/// key. A failure is an error, since pairing with an identity that was never
/// saved leaves the device paired with a host that will not exist next launch.
fn persist_host_identity(
    storage_dir: &str,
    pairing_file: &RpPairingFile,
    alt_irk: [u8; 16],
) -> Result<(), IosError> {
    let dir = PathBuf::from(storage_dir);
    let save = |name: &str, bytes: &[u8]| {
        let path = dir.join(name);
        crate::ios_wireless::write_private(&path, bytes)
            .map_err(|error| IosError::Other(format!("failed to save {}: {error}", path.display())))
    };
    std::fs::create_dir_all(&dir)
        .map_err(|error| IosError::Other(format!("failed to create {storage_dir}: {error}")))?;
    save(HOST_IDENTITY_FILE, &pairing_file.to_bytes()[..])?;
    save(HOST_ALT_IRK_FILE, &alt_irk[..])
}

/// One installed app.
pub struct IosAppInfo {
    pub bundle_id: String,
    /// `CFBundleDisplayName`, falling back to `CFBundleName`.
    pub name: Option<String>,
    /// `CFBundleShortVersionString`.
    pub version: Option<String>,
    /// `CFBundleVersion`: the build number.
    pub build: Option<String>,
    /// `CFBundleExecutable`: the process name the app's log lines carry, which
    /// is rarely its bundle identifier.
    pub executable: Option<String>,
    /// Apple's own, preinstalled (`ApplicationType` `System`).
    pub is_system: bool,
    /// Signed with the `get-task-allow` entitlement: a debug build, from
    /// Xcode or `flutter run`. Only these let house_arrest into their data.
    pub is_debuggable: bool,
}

/// Lists installed apps, in the order installation_proxy returns them.
///
/// Only user apps unless `include_system`, matching what `ideviceinstaller`
/// reports by default. System apps leave out the ~200 tagged `hidden`: UI
/// services such as `SafariViewService`, which have no home-screen icon.
/// Ordering and capping are presentation concerns and are applied above,
/// identically for both backends.
///
/// Uses `Browse`, as `ideviceinstaller` does, rather than the client's
/// `get_apps` (`Lookup`): that returns a `HashMap`, whose iteration order is
/// randomized per process, and the device-home card takes the first few.
pub async fn list_ios_apps(
    udid: String,
    include_system: bool,
) -> Result<Vec<IosAppInfo>, IosError> {
    let mut client = installation_proxy(&udid).await?;

    const ATTRIBUTES: [&str; 9] = [
        "CFBundleIdentifier",
        "CFBundleDisplayName",
        "CFBundleName",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "CFBundleExecutable",
        "ApplicationType",
        "SBAppTags",
        "Entitlements",
    ];
    let mut options = plist::Dictionary::new();
    // "User" is the filter `ideviceinstaller` applies by default.
    let application_type = if include_system { "Any" } else { "User" };
    options.insert("ApplicationType".into(), application_type.into());
    options.insert(
        "ReturnAttributes".into(),
        Value::Array(ATTRIBUTES.iter().map(|&key| key.into()).collect()),
    );
    let apps = client.browse(Some(Value::Dictionary(options))).await?;

    Ok(apps
        .iter()
        .filter(|value| !is_hidden_app(value))
        .filter_map(|value| {
            Some(IosAppInfo {
                bundle_id: string_value(value, "CFBundleIdentifier")?,
                name: string_value(value, "CFBundleDisplayName")
                    .or_else(|| string_value(value, "CFBundleName")),
                version: string_value(value, "CFBundleShortVersionString"),
                build: string_value(value, "CFBundleVersion"),
                executable: string_value(value, "CFBundleExecutable"),
                is_system: string_value(value, "ApplicationType").as_deref() == Some("System"),
                is_debuggable: value
                    .as_dictionary()
                    .and_then(|app| app.get("Entitlements"))
                    .and_then(Value::as_dictionary)
                    .and_then(|entitlements| entitlements.get("get-task-allow"))
                    .and_then(Value::as_boolean)
                    .unwrap_or(false),
            })
        })
        .collect())
}

/// Whether SpringBoard keeps the app off the home screen (`SBAppTags`
/// contains `hidden`).
fn is_hidden_app(values: &Value) -> bool {
    values
        .as_dictionary()
        .and_then(|dictionary| dictionary.get("SBAppTags"))
        .and_then(Value::as_array)
        .is_some_and(|tags| tags.iter().any(|tag| tag.as_string() == Some("hidden")))
}

/// Installs a `.ipa` from a **host** path.
///
/// InstallationProxy's `Install` takes a path inside the device's own AFC jail,
/// not a host path — handing it one fails with `MissingPackagePath`. So the
/// package has to be uploaded to `PublicStaging` over AFC first and the staged
/// path passed instead, which is what `ideviceinstaller` does too and what
/// `utils::installation` wraps.
///
/// It also exposes a progress callback the CLI has no equivalent for; wiring it
/// to a Dart stream is a UI change and is deliberately not part of this port.
pub async fn install_ios_app(udid: String, package_path: String) -> Result<(), IosError> {
    match route_for(&udid).await? {
        Route::Usb { provider, .. } => {
            idevice::utils::installation::install_package(&provider, &package_path, None).await?
        }
        Route::Tunnel(mut tunnel) => {
            idevice::utils::installation::install_package_rsd(
                &mut tunnel.adapter,
                &mut tunnel.handshake,
                &package_path,
                None,
            )
            .await?
        }
    }
    Ok(())
}

/// Takes a bundle identifier, so unlike install it needs no staging.
pub async fn uninstall_ios_app(udid: String, bundle_id: String) -> Result<(), IosError> {
    let mut client = installation_proxy(&udid).await?;
    client.uninstall(bundle_id, None).await?;
    Ok(())
}

/// The app's home-screen icon as PNG bytes, from SpringBoard: 192×192 on an
/// iPhone 16, already masked to the rounded icon shape.
///
/// A plain lockdown service, so unlike the mirror's CoreDevice services it
/// needs no tunnel or developer disk image. A connection per icon costs about
/// 80 ms, cheap enough for the Apps pane, which fetches a few at a time as
/// tiles are built. A bundle ID that isn't installed still gets an icon (a
/// placeholder), so ask only about listed apps.
pub async fn fetch_ios_app_icon(udid: String, bundle_id: String) -> Result<Vec<u8>, IosError> {
    let mut springboard: SpringBoardServicesClient = route_for(&udid).await?.connect().await?;
    Ok(springboard.get_icon_pngdata(bundle_id).await?)
}

/// Where the app's bundle lives on the phone (installation_proxy's `Path`),
/// e.g. `/private/var/containers/Bundle/Application/<uuid>/Notes.app`.
pub(crate) async fn ios_app_bundle_path(udid: &str, bundle_id: &str) -> Result<String, IosError> {
    let mut client = installation_proxy(udid).await?;
    let apps = client
        .get_apps(Some("Any"), Some(vec![bundle_id.to_string()]))
        .await?;
    apps.get(bundle_id)
        .and_then(|app| string_value(app, "Path"))
        .ok_or_else(|| IosError::Other(format!("{bundle_id} is not installed")))
}

async fn installation_proxy(udid: &str) -> Result<InstallationProxyClient, IosError> {
    route_for(udid).await?.connect().await
}

/// Copies crash reports off the device into `output_dir`, returning the paths
/// written.
///
/// Mirrors `idevicecrashreport -k -e <dir>`: reports are left on the device and
/// written out as files, because the crash-report viewer re-reads them from
/// disk. Walks subdirectories (devices keep a `Retired/` folder) and takes only
/// `.ips`/`.crash`, matching what the CLI backend collects.
pub async fn pull_ios_crash_reports(
    udid: String,
    output_dir: String,
) -> Result<Vec<String>, IosError> {
    // The service is an AFC endpoint rooted at the crash report directory.
    let mut afc = route_for(&udid)
        .await?
        .connect::<CrashReportCopyMobileClient>()
        .await?
        .to_afc_client();

    let mut written = Vec::new();
    let mut pending = vec![".".to_string()];

    while let Some(directory) = pending.pop() {
        // A directory we cannot read (permissions, a race with the device
        // reaping reports) should not fail the whole pull.
        let Ok(entries) = afc.list_dir(directory.clone()).await else {
            continue;
        };

        for entry in entries {
            if entry == "." || entry == ".." {
                continue;
            }
            let path = if directory == "." {
                entry.clone()
            } else {
                format!("{directory}/{entry}")
            };

            let Ok(info) = afc.get_file_info(path.clone()).await else {
                continue;
            };

            if info.st_ifmt == "S_IFDIR" {
                pending.push(path);
                continue;
            }
            if !is_crash_report(&entry) {
                continue;
            }

            let Ok(bytes) = read_afc_file(&mut afc, &path).await else {
                continue;
            };

            // Flatten into output_dir: the viewer keys reports by file name, and
            // the CLI backend's recursive collect ignored directory structure too.
            let destination = format!("{output_dir}/{entry}");
            if tokio::fs::write(&destination, bytes).await.is_ok() {
                written.push(destination);
            }
        }
    }

    Ok(written)
}

fn is_crash_report(name: &str) -> bool {
    let lower = name.to_lowercase();
    lower.ends_with(".ips") || lower.ends_with(".crash")
}

async fn read_afc_file(afc: &mut AfcClient, path: &str) -> Result<Vec<u8>, IdeviceError> {
    let mut descriptor = afc.open(path, AfcFopenMode::RdOnly).await?;
    let bytes = descriptor.read_entire().await?;
    descriptor.close().await?;
    Ok(bytes)
}

/// One entry in an AFC directory listing.
pub struct IosFileEntry {
    pub name: String,
    /// `"S_IFDIR"`, `"S_IFREG"`, `"S_IFLNK"`, … straight from AFC, mapped to
    /// the shared entry type in Dart.
    pub kind: String,
    pub size_bytes: u64,
    /// Milliseconds since the epoch, or `None` when AFC reports no timestamp.
    pub modified_ms: Option<i64>,
    pub link_target: Option<String>,
}

/// Lists an AFC directory, with attributes.
///
/// One `get_file_info` per entry, as AFC has no batched stat — but over a
/// single connection, where the CLI backend had to drive an interactive REPL
/// and re-associate output with commands by splitting on the prompt.
pub async fn list_ios_files(udid: String, path: String) -> Result<Vec<IosFileEntry>, IosError> {
    let mut afc = afc_client(&udid).await?;
    let names = afc.list_dir(path.clone()).await?;

    let mut entries = Vec::new();
    for name in names {
        if name == "." || name == ".." {
            continue;
        }

        let full = join_afc_path(&path, &name);
        // An entry that vanishes between listing and stat is skipped rather
        // than failing the whole listing.
        let Ok(info) = afc.get_file_info(full).await else {
            continue;
        };

        entries.push(IosFileEntry {
            name,
            kind: info.st_ifmt.clone(),
            size_bytes: info.size as u64,
            modified_ms: Some(info.modified.and_utc().timestamp_millis()),
            link_target: info.st_link_target.clone(),
        });
    }

    Ok(entries)
}

pub async fn create_ios_directory(udid: String, path: String) -> Result<(), IosError> {
    let mut afc = afc_client(&udid).await?;
    afc.mk_dir(path).await?;
    Ok(())
}

pub async fn rename_ios_path(udid: String, from: String, to: String) -> Result<(), IosError> {
    let mut afc = afc_client(&udid).await?;
    afc.rename(from, to).await?;
    Ok(())
}

/// Deletes a file or directory. Recursive, matching the CLI backend's `rm`
/// (which prompts for confirmation on a non-empty path; AFC has no prompt).
pub async fn delete_ios_path(udid: String, path: String) -> Result<(), IosError> {
    let mut afc = afc_client(&udid).await?;
    afc.remove_all(path).await?;
    Ok(())
}

/// Copies a device file or directory tree to `local_path`.
pub async fn download_ios_path(
    udid: String,
    device_path: String,
    local_path: String,
) -> Result<(), IosError> {
    let mut afc = afc_client(&udid).await?;
    download_recursive(&mut afc, &device_path, &local_path).await
}

/// Copies a local file or directory tree to `device_path`.
pub async fn upload_ios_path(
    udid: String,
    local_path: String,
    device_path: String,
) -> Result<(), IosError> {
    let mut afc = afc_client(&udid).await?;
    upload_recursive(&mut afc, &local_path, &device_path).await
}

async fn download_recursive(
    afc: &mut AfcClient,
    device_path: &str,
    local_path: &str,
) -> Result<(), IosError> {
    let info = afc.get_file_info(device_path.to_string()).await?;

    if info.st_ifmt != "S_IFDIR" {
        // Streamed a chunk at a time: an app container or a video can be
        // gigabytes, and nothing here needs the whole file in memory.
        let mut descriptor = afc.open(device_path, AfcFopenMode::RdOnly).await?;
        let mut file = tokio::fs::File::create(local_path)
            .await
            .map_err(|error| IosError::Other(error.to_string()))?;
        loop {
            let chunk = descriptor.read_n(AFC_TRANSFER_CHUNK).await?;
            if chunk.is_empty() {
                break;
            }
            file.write_all(&chunk)
                .await
                .map_err(|error| IosError::Other(error.to_string()))?;
        }
        file.flush()
            .await
            .map_err(|error| IosError::Other(error.to_string()))?;
        descriptor.close().await?;
        return Ok(());
    }

    tokio::fs::create_dir_all(local_path)
        .await
        .map_err(|error| IosError::Other(error.to_string()))?;

    for name in afc.list_dir(device_path.to_string()).await? {
        if name == "." || name == ".." {
            continue;
        }
        Box::pin(download_recursive(
            afc,
            &join_afc_path(device_path, &name),
            &format!("{local_path}/{name}"),
        ))
        .await?;
    }
    Ok(())
}

async fn upload_recursive(
    afc: &mut AfcClient,
    local_path: &str,
    device_path: &str,
) -> Result<(), IosError> {
    let metadata = tokio::fs::metadata(local_path)
        .await
        .map_err(|error| IosError::Other(error.to_string()))?;

    if !metadata.is_dir() {
        let mut file = tokio::fs::File::open(local_path)
            .await
            .map_err(|error| IosError::Other(error.to_string()))?;
        let mut descriptor = afc.open(device_path, AfcFopenMode::WrOnly).await?;
        let mut buffer = vec![0u8; AFC_TRANSFER_CHUNK];
        loop {
            let read = file
                .read(&mut buffer)
                .await
                .map_err(|error| IosError::Other(error.to_string()))?;
            if read == 0 {
                break;
            }
            descriptor.write_entire(&buffer[..read]).await?;
        }
        descriptor.close().await?;
        return Ok(());
    }

    // Already existing is fine — this mirrors `put -rf`.
    let _ = afc.mk_dir(device_path.to_string()).await;

    let mut children = tokio::fs::read_dir(local_path)
        .await
        .map_err(|error| IosError::Other(error.to_string()))?;

    while let Ok(Some(child)) = children.next_entry().await {
        let name = child.file_name().to_string_lossy().to_string();
        Box::pin(upload_recursive(
            afc,
            &child.path().to_string_lossy(),
            &join_afc_path(device_path, &name),
        ))
        .await?;
    }
    Ok(())
}

/// Bytes per AFC read or write while transferring files — the most the crate
/// (and libimobiledevice's afcclient) sends in one packet.
const AFC_TRANSFER_CHUNK: usize = 1024 * 1024;

fn join_afc_path(parent: &str, name: &str) -> String {
    if parent.ends_with('/') {
        format!("{parent}{name}")
    } else {
        format!("{parent}/{name}")
    }
}

async fn afc_client(udid: &str) -> Result<AfcClient, IosError> {
    route_for(udid).await?.connect().await
}

/// How one device's services are reached.
enum Route {
    /// Through usbmuxd — over USB, or Wi-Fi sync when usbmuxd offers only that.
    Usb {
        provider: UsbmuxdProvider,
        is_network: bool,
    },
    /// Through a remote-pairing tunnel to a wireless device.
    Tunnel(crate::ios_wireless::TunnelRoute),
}

impl Route {
    fn is_network(&self) -> bool {
        match self {
            Route::Usb { is_network, .. } => *is_network,
            Route::Tunnel(_) => true,
        }
    }

    /// Opens a service. Over the tunnel each one is its RSD `*.shim.remote`
    /// counterpart, which speaks the same protocol once connected.
    async fn connect<S: IdeviceService + RsdService>(self) -> Result<S, IosError> {
        Ok(match self {
            Route::Usb { provider, .. } => S::connect(&provider).await?,
            Route::Tunnel(mut tunnel) => {
                S::connect_rsd(&mut tunnel.adapter, &mut tunnel.handshake).await?
            }
        })
    }

    /// Opens lockdownd. usbmuxd's needs a session started from the stored
    /// pairing record; the tunnel's trusted lockdown is authenticated already.
    async fn lockdown(self) -> Result<LockdownClient, IosError> {
        match self {
            Route::Usb { provider, .. } => {
                let mut lockdown = LockdownClient::connect(&provider).await?;
                lockdown
                    .start_session(&provider.get_pairing_file().await?)
                    .await?;
                Ok(lockdown)
            }
            route @ Route::Tunnel(_) => route.connect().await,
        }
    }
}

/// Resolves a UDID to a route — every per-device call starts here.
///
/// usbmuxd first, so a device on a cable keeps using it; the tunnel only when
/// usbmuxd does not know the device (or is not running at all).
async fn route_for(udid: &str) -> Result<Route, IosError> {
    match usbmuxd_device(udid).await {
        Ok(device) => {
            let address = UsbmuxdAddr::from_env_var().unwrap_or_default();
            Ok(Route::Usb {
                is_network: is_network(&device),
                provider: device.to_provider(address, CLIENT_LABEL),
            })
        }
        Err(error) => crate::ios_wireless::route(udid)
            .map(Route::Tunnel)
            .ok_or(error),
    }
}

/// Resolves a UDID to a usbmuxd provider, for the services that only run
/// over usbmuxd (the screen mirror, app control and the CoreDevice tunnel).
/// A wireless-only device is not found here; see [`route_for`].
pub(crate) async fn provider_for(udid: &str) -> Result<UsbmuxdProvider, IosError> {
    let device = usbmuxd_device(udid).await?;
    let address = UsbmuxdAddr::from_env_var().unwrap_or_default();
    Ok(device.to_provider(address, CLIENT_LABEL))
}

/// Finds `udid` in usbmuxd's list. A device listed for both transports
/// resolves to its USB entry; the crate's `get_device` would take whichever
/// came first.
async fn usbmuxd_device(udid: &str) -> Result<UsbmuxdDevice, IosError> {
    let mut usbmuxd = connect_usbmuxd().await?;
    let mut matches: Vec<UsbmuxdDevice> = usbmuxd
        .get_devices()
        .await?
        .into_iter()
        .filter(|device| device.udid == udid)
        .collect();
    matches.sort_by_key(is_network);
    matches
        .into_iter()
        .next()
        .ok_or_else(|| IosError::DeviceNotFound(format!("{udid} is not connected")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::DateTime;

    #[test]
    fn mdns_hostname_takes_a_uuid_prefix_and_never_panics() {
        assert_eq!(
            mdns_hostname("2BE6E510-0325-4365-923E-B14C6F57DB3A"),
            "eagly-2BE6E510.local."
        );
        assert_eq!(mdns_hostname("ab"), "eagly-ab.local.");
        assert_eq!(mdns_hostname("ééééé-12"), "eagly-12.local.");
        assert_eq!(mdns_hostname(""), "eagly-host.local.");
    }

    #[test]
    fn only_an_answer_without_a_record_means_there_is_none() {
        assert!(is_missing_pair_record(&IdeviceError::UnexpectedResponse(
            "missing PairRecordData in pair record response".into()
        )));
        assert!(!is_missing_pair_record(&IdeviceError::Socket(
            std::io::ErrorKind::UnexpectedEof.into()
        )));
        assert!(!is_missing_pair_record(&IdeviceError::DeviceNotFound));
    }

    /// A record as idevice 0.1.68 builds it: `from_timestamp(seconds,
    /// microseconds).naive_local()` — UTC, with micros in the nanos field.
    fn record(seconds: i64, microseconds: u32, message: &str) -> OsTraceLog {
        OsTraceLog {
            pid: 42,
            timestamp: DateTime::from_timestamp(seconds, microseconds)
                .unwrap()
                .naive_local(),
            level: LogLevel::Error,
            image_name: "/System/Library/Frameworks/QuartzCore.framework/QuartzCore".into(),
            filename: "/usr/libexec/backboardd".into(),
            message: message.into(),
            label: None,
            procid: 42,
            thread_id: 1_036_839,
            image_offset: 0,
            image_uuid: Default::default(),
            process_image_uuid: Default::default(),
            mach_timestamp: 0,
        }
    }

    #[test]
    fn formats_in_host_local_time_with_microseconds() {
        let seconds = 1_792_000_000;
        let expected_clock = Local
            .timestamp_opt(seconds, 0)
            .unwrap()
            .format("%b %e %H:%M:%S");

        assert_eq!(
            format_os_trace_log(&record(seconds, 1_234, "boom")),
            format!("{expected_clock}.001234 backboardd(QuartzCore)[42:1036839] <Error>: boom"),
        );
    }

    /// Runs [`forward_in_batches`] to the end and returns what it sent.
    async fn batches_of(
        records: UnboundedReceiver<u32>,
        stop: &CancellationToken,
        window: Duration,
        max: usize,
    ) -> Vec<Vec<u32>> {
        let mut sent = Vec::new();
        forward_in_batches(records, stop, window, max, |batch| {
            sent.push(batch);
            true
        })
        .await;
        sent
    }

    #[tokio::test]
    async fn batches_records_that_arrive_together_in_order() {
        let (tx, rx) = unbounded_channel();
        (0..5).for_each(|n| tx.send(n).unwrap());
        drop(tx);

        let sent = batches_of(rx, &CancellationToken::new(), Duration::from_secs(5), 1000).await;

        // Closing the channel sends the open batch rather than waiting out the window.
        assert_eq!(sent, vec![vec![0, 1, 2, 3, 4]]);
    }

    #[tokio::test]
    async fn a_full_batch_goes_out_without_waiting() {
        let (tx, rx) = unbounded_channel();
        (0..2500).for_each(|n| tx.send(n).unwrap());
        drop(tx);

        let sent = batches_of(rx, &CancellationToken::new(), Duration::from_secs(5), 1000).await;

        assert_eq!(
            sent.iter().map(Vec::len).collect::<Vec<_>>(),
            [1000, 1000, 500]
        );
        assert_eq!(sent.concat(), (0..2500).collect::<Vec<_>>());
    }

    #[tokio::test]
    async fn the_window_closes_a_batch_while_the_stream_stays_open() {
        let (tx, rx) = unbounded_channel();
        let stop = CancellationToken::new();
        let forward = tokio::spawn({
            let stop = stop.clone();
            async move { batches_of(rx, &stop, Duration::from_millis(20), 1000).await }
        });

        tx.send(1).unwrap();
        tx.send(2).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        tx.send(3).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;
        drop(tx);

        assert_eq!(forward.await.unwrap(), vec![vec![1, 2], vec![3]]);
    }

    #[tokio::test]
    async fn a_stop_drops_the_open_batch() {
        let (tx, rx) = unbounded_channel();
        let stop = CancellationToken::new();
        tx.send(1).unwrap();
        stop.cancel();

        let sent = batches_of(rx, &stop, Duration::from_secs(5), 1000).await;

        assert!(sent.is_empty());
        drop(tx);
    }

    #[tokio::test]
    async fn ends_when_send_fails() {
        let (tx, rx) = unbounded_channel();
        (0..3).for_each(|n| tx.send(n).unwrap());
        let mut calls = 0;

        // The channel stays open: only the failed send can end this.
        forward_in_batches(
            rx,
            &CancellationToken::new(),
            Duration::from_millis(10),
            1,
            |_| {
                calls += 1;
                false
            },
        )
        .await;

        assert_eq!(calls, 1);
        drop(tx);
    }

    /// Whether `thread_id` really is the emitting thread: Darwin thread IDs are
    /// unique system-wide, so one never turns up under two processes, while a
    /// thread logs more than once. Reads 3,000 records. Needs a phone:
    /// `EAGLY_TEST_IOS_UDID=<udid> cargo test --release syslog_thread_ids -- --ignored --nocapture`
    #[tokio::test(flavor = "multi_thread")]
    #[ignore]
    async fn syslog_thread_ids() {
        let udid = std::env::var("EAGLY_TEST_IOS_UDID").expect("EAGLY_TEST_IOS_UDID");
        let Ok(provider) = provider_for(&udid).await else {
            panic!("no device")
        };
        let Ok(client) = OsTraceRelayClient::connect(&provider).await else {
            panic!("no os_trace_relay")
        };
        let Ok(mut receiver) = client.start_trace(None).await else {
            panic!("no trace")
        };

        let mut owners = HashMap::<u64, u32>::new();
        let mut records_per_thread = HashMap::<u64, usize>::new();
        for read in 0..3_000 {
            let next =
                tokio::time::timeout(std::time::Duration::from_secs(20), receiver.next()).await;
            let Ok(next) = next else {
                panic!("no record in 20 s after {read}")
            };
            let log = match next {
                Ok(log) => log,
                Err(error) if is_skippable_record_error(&error) => continue,
                Err(error) => panic!("relay failed: {error:?}"),
            };
            if read < 5 {
                println!("{}", format_os_trace_log(&log));
            }
            assert_ne!(log.thread_id, 0, "no thread ID: {log:?}");
            assert_ne!(log.thread_id, log.pid as u64, "thread ID is the pid");
            let owner = *owners.entry(log.thread_id).or_insert(log.pid);
            assert_eq!(
                owner, log.pid,
                "thread {} logged from pid {owner} and pid {}",
                log.thread_id, log.pid,
            );
            *records_per_thread.entry(log.thread_id).or_default() += 1;
        }

        let repeated = records_per_thread.values().filter(|&&n| n > 1).count();
        println!(
            "{} threads in {} processes, {repeated} of them logged more than once",
            owners.len(),
            owners
                .values()
                .collect::<std::collections::HashSet<_>>()
                .len(),
        );
        assert!(repeated > 0, "no thread logged twice");
    }

    #[test]
    fn skips_only_record_decode_errors() {
        let unexpected = |detail: &str| IdeviceError::UnexpectedResponse(detail.into());

        assert!(is_skippable_record_error(&unexpected(
            "unknown log level byte value"
        )));
        assert!(is_skippable_record_error(&unexpected(
            "invalid timestamp in log packet"
        )));
        assert!(!is_skippable_record_error(&unexpected(
            "expected leading byte 0x02 at start of log packet"
        )));
        assert!(!is_skippable_record_error(
            &IdeviceError::NoEstablishedConnection
        ));
    }

    /// What the Apps pane lists, with the fields it relies on. Needs a phone:
    /// `EAGLY_TEST_IOS_UDID=<udid> cargo test --release app_list -- --ignored --nocapture`
    #[tokio::test(flavor = "multi_thread")]
    #[ignore]
    async fn app_list() {
        let udid = std::env::var("EAGLY_TEST_IOS_UDID").expect("EAGLY_TEST_IOS_UDID");
        let started = std::time::Instant::now();
        let Ok(apps) = list_ios_apps(udid.clone(), false).await else {
            panic!("no app list")
        };
        println!(
            "{} apps in {} ms",
            apps.len(),
            started.elapsed().as_millis()
        );
        assert!(!apps.is_empty(), "no user apps");
        // View Logs filters by the executable: an app without one can't be found.
        let unnamed: Vec<_> = apps
            .iter()
            .filter(|app| app.executable.is_none())
            .map(|app| &app.bundle_id)
            .collect();
        assert!(unnamed.is_empty(), "no executable: {unnamed:?}");
        let unbuilt: Vec<_> = apps
            .iter()
            .filter(|app| app.build.is_none())
            .map(|app| &app.bundle_id)
            .collect();
        assert!(unbuilt.is_empty(), "no build number: {unbuilt:?}");
        println!(
            "{} debug build(s)",
            apps.iter().filter(|app| app.is_debuggable).count()
        );
        assert!(
            apps.iter().all(|app| !app.is_system),
            "a system app among user apps"
        );

        let started = std::time::Instant::now();
        let Ok(all) = list_ios_apps(udid.clone(), true).await else {
            panic!("no app list with system apps")
        };
        let system: Vec<_> = all.iter().filter(|app| app.is_system).collect();
        println!(
            "with system apps: {} ({} system) in {} ms: {}",
            all.len(),
            system.len(),
            started.elapsed().as_millis(),
            system
                .iter()
                .map(|app| app.name.as_deref().unwrap_or(&app.bundle_id))
                .collect::<Vec<_>>()
                .join(", "),
        );
        assert_eq!(all.len() - system.len(), apps.len(), "user apps differ");
        assert!(!system.is_empty(), "no system apps");
    }

    /// Every user app's icon, each on its own connection as the Apps pane asks
    /// for them, then all of them again four at a time, as the pane fetches.
    /// Set `EAGLY_TEST_ICON_DIR` to keep the PNGs. Needs a phone:
    /// `EAGLY_TEST_IOS_UDID=<udid> cargo test --release app_icons -- --ignored --nocapture`
    #[tokio::test(flavor = "multi_thread")]
    #[ignore]
    async fn app_icons() {
        let udid = std::env::var("EAGLY_TEST_IOS_UDID").expect("EAGLY_TEST_IOS_UDID");
        let Ok(apps) = list_ios_apps(udid.clone(), false).await else {
            panic!("no app list")
        };
        assert!(!apps.is_empty(), "no user apps to fetch icons for");

        let mut took = Vec::new();
        for app in &apps {
            let asked = std::time::Instant::now();
            let Ok(png) = fetch_ios_app_icon(udid.clone(), app.bundle_id.clone()).await else {
                panic!("no icon for {}", app.bundle_id)
            };
            took.push(asked.elapsed().as_millis());
            assert!(
                png.starts_with(b"\x89PNG\r\n\x1a\n"),
                "{} is not a PNG",
                app.bundle_id
            );
            // IHDR is always the first chunk: width, then height, after its type.
            let width = u32::from_be_bytes(png[16..20].try_into().unwrap());
            let height = u32::from_be_bytes(png[20..24].try_into().unwrap());
            println!("{}: {width}×{height}, {} bytes", app.bundle_id, png.len());
            if let Ok(dir) = std::env::var("EAGLY_TEST_ICON_DIR") {
                std::fs::write(format!("{dir}/{}.png", app.bundle_id), &png).unwrap();
            }
        }
        took.sort();
        println!(
            "{} icons, each {} ms median ({}–{} ms)",
            took.len(),
            took[took.len() / 2],
            took[0],
            took[took.len() - 1],
        );

        let started = std::time::Instant::now();
        for batch in apps.chunks(4) {
            let fetches: Vec<_> = batch
                .iter()
                .map(|app| tokio::spawn(fetch_ios_app_icon(udid.clone(), app.bundle_id.clone())))
                .collect();
            for fetch in fetches {
                assert!(
                    fetch.await.unwrap().is_ok(),
                    "an icon failed four at a time"
                );
            }
        }
        println!(
            "all {} again, four at a time: {:.1} s",
            apps.len(),
            started.elapsed().as_secs_f64(),
        );
    }
}
