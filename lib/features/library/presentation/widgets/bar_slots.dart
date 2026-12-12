/// How a bar with a fixed number of cells holds a list of tools (UI-45).
///
/// They all sit on the bar when they fit. Otherwise the bar keeps the first
/// `slots - 1` and its last cell opens the rest, so "more" always holds two
/// tools or more: a lone extra one takes that cell itself.
({List<T> bar, List<T> more}) splitBarTools<T>(
  List<T> tools, {
  required int slots,
}) {
  assert(slots >= 2, 'a bar with "more" needs a cell for another tool');
  if (tools.length <= slots) return (bar: tools, more: <T>[]);
  return (bar: tools.sublist(0, slots - 1), more: tools.sublist(slots - 1));
}

/// The rows a tray of at most [columns] a row lays [tools] in, top first.
List<List<T>> trayRows<T>(List<T> tools, {required int columns}) => [
  for (var i = 0; i < tools.length; i += columns)
    tools.sublist(i, i + columns < tools.length ? i + columns : tools.length),
];
