import 'package:eagly/features/logs/presentation/components/built_row_registry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late RowIdIndex<int> index;

  setUp(() => index = RowIdIndex<int>((id) => id));

  test('finds every row of an ascending list', () {
    final rows = [for (var i = 1; i <= 500; i++) i];
    for (var i = 0; i < rows.length; i++) {
      expect(index.indexOf(rows, rows[i]), i);
    }
    expect(index.indexOf(rows, 501), isNull);
    expect(index.indexOf(rows, 0), isNull);
  });

  test('finds a row whose id is far out of order', () {
    // An imported log: its restart marker is made after its lines, so it
    // carries the largest id near the top.
    final rows = [1, 2, 3, 201, for (var i = 4; i <= 200; i++) i];
    expect(index.indexOf(rows, 201), 3);
    expect(index.indexOf(rows, 150), rows.indexOf(150));
    expect(index.indexOf(rows, 202), isNull);
  });

  test('follows a list changed in place', () {
    final rows = [1, 2, 3, 201, for (var i = 4; i <= 200; i++) i];
    expect(index.indexOf(rows, 201), 3);

    // The head is evicted and lines are appended to the same list.
    rows.removeRange(0, 2);
    rows.addAll([202, 203]);
    expect(index.indexOf(rows, 201), 1);
    expect(index.indexOf(rows, 1), isNull);

    // Evicted past the marker.
    rows.removeRange(0, 2);
    expect(index.indexOf(rows, 201), isNull);
    expect(index.indexOf(rows, 4), 0);
  });
}
