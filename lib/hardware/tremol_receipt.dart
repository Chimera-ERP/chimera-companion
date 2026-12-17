import 'contracts.dart';
import 'text_encoding.dart';

// Romanian ZFPLab 2601151250, §§2.6.5 and 2.6.16. The last six bytes of
// NamePLU are reserved for the unit. Use the same conservative PrintText
// width as the FP21 non-fiscal document path.
const _nameWidth = 30;
const _textWidth = 40;

typedef TremolArticle = ({List<int> name, List<List<int>> notes});

String _label(String text) {
  if (RegExp(r'[\x00-\x1f\x7f;`]').hasMatch(text)) {
    throw ArgumentError('Unsupported Tremol receipt character');
  }
  // Transcribe only Romanian letters missing from Windows-1252.
  return text
      .trim()
      .replaceAll(RegExp(' +'), ' ')
      .replaceAll('ă', 'a')
      .replaceAll('Ă', 'A')
      .replaceAll(RegExp('[șş]'), 's')
      .replaceAll(RegExp('[ȘŞ]'), 'S')
      .replaceAll(RegExp('[țţ]'), 't')
      .replaceAll(RegExp('[ȚŢ]'), 'T');
}

List<int> _encode(String text) => encodeFiscalText(text, maxBytes: text.length);

// CP1252 is single-byte. Split the encoded value, never a UTF-8 sequence.
int _breakAt(List<int> text, int start, int width) {
  final limit = start + width;
  if (limit >= text.length) return text.length;
  for (int i = limit; i > start; i--) {
    if (text[i] == 0x20) return i;
  }
  return limit;
}

TremolArticle prepareTremolArticle(FiscalLine line, {required bool fp21}) {
  if (!fp21) {
    return (
      name: encodeFiscalText(line.name, maxBytes: _nameWidth),
      notes: const [],
    );
  }
  final label = _label(line.name);
  final name = _encode(
    label.length > _nameWidth ? label.replaceAll(' · ', ' ') : label,
  );
  final end = _breakAt(name, 0, _nameWidth);
  final notes = <List<int>>[];

  void appendText(List<int> text, int start, String prefix) {
    while (start < text.length) {
      if (text[start] == 0x20) {
        start++;
        continue;
      }
      final stop = _breakAt(text, start, _textWidth - prefix.length);
      notes.add([...prefix.codeUnits, ...text.sublist(start, stop)]);
      start = stop;
      prefix = '    ';
    }
  }

  appendText(name, end, '  ');
  for (final option in line.customizations) {
    final text = '${_label(option.group)}: ${_label(option.value)}';
    appendText(_encode(text), 0, '  - ');
  }
  return (name: name.sublist(0, end), notes: notes);
}
