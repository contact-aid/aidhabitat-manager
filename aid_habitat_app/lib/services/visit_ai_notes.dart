import 'dart:async';
import 'dart:convert';

const visitAiMetadataKey = 'visitAiInsertions';

String appendVisitParagraph(String original, String addition) =>
    addition.trim().isEmpty
    ? original
    : '$original${original.isEmpty ? '' : '\n\n'}${addition.trim()}';

Map<String, dynamic> visitAiInsertions(Map<String, dynamic> drawing) =>
    Map<String, dynamic>.from(drawing[visitAiMetadataKey] as Map? ?? {});

/// Remplace le texte d'une note en gardant tout le reste du `drawing_json`
/// (traits, cases médicales, reçus `visitAiInsertions`, marqueurs
/// d'initialisation). Renvoie `null` si le texte est déjà celui-là.
///
/// Utilisé par la pop-up de note : avant, elle réécrivait la note avec
/// seulement `{text, strokes}`. Sans les reçus, [preserveUnseenVisitInsertions]
/// croyait que l'ergo n'avait jamais vu le paragraphe de l'assistant de
/// visite et le recollait à la fin → texte modifié + ancien paragraphe.
String? replaceNoteText(String? existingJson, String text) {
  var drawing = <String, dynamic>{'version': 1, 'strokes': <dynamic>[]};
  if (existingJson != null && existingJson.trim().isNotEmpty) {
    try {
      final decoded = jsonDecode(existingJson);
      if (decoded is Map<String, dynamic>) {
        if (decoded['deleted'] != true && decoded['text']?.toString() == text) {
          return null;
        }
        drawing = Map<String, dynamic>.from(decoded)..remove('deleted');
      }
    } catch (_) {
      // Note illisible : on repart d'une note vide plutôt que de bloquer.
    }
  }
  return jsonEncode({...drawing, 'text': text});
}

/// A stale editor snapshot can precede an automatic insertion. Carry forward
/// any insertion it has not seen. Once the editor knows the receipt, its own
/// changes (including deleting the generated prose) are preserved verbatim.
String preserveUnseenVisitInsertions(String incoming, String? stored) {
  if (stored == null || !stored.contains(visitAiMetadataKey)) return incoming;
  final drawing = incoming.trim().isEmpty
      ? <String, dynamic>{'text': '', 'strokes': []}
      : jsonDecode(incoming) as Map<String, dynamic>;
  final previous = jsonDecode(stored) as Map<String, dynamic>;
  final known = visitAiInsertions(drawing);
  for (final entry in visitAiInsertions(previous).entries) {
    if (known.containsKey(entry.key)) continue;
    drawing['text'] = appendVisitParagraph(
      drawing['text']?.toString() ?? '',
      entry.value.toString(),
    );
    known[entry.key] = entry.value;
  }
  if (known.isNotEmpty) drawing[visitAiMetadataKey] = known;
  return jsonEncode(drawing);
}

class VisitNoteInsertion {
  const VisitNoteInsertion(
    this.patientId,
    this.tabKey,
    this.receipt,
    this.text,
  );
  final String patientId;
  final String tabKey;
  final String receipt;
  final String text;
}

class VisitNoteEvents {
  static final _events = StreamController<VisitNoteInsertion>.broadcast(
    sync: true,
  );
  static Stream<VisitNoteInsertion> get stream => _events.stream;
  static void emit(VisitNoteInsertion insertion) => _events.add(insertion);
}
