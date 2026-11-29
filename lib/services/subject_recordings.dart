import 'dart:async';

import 'package:firebase_database/firebase_database.dart';

Stream<List<Map<dynamic, dynamic>>> watchSubjectRecordings(
  String classId,
  String subjectId,
) {
  final recordings = FirebaseDatabase.instance
      .ref('recorded_classes')
      .child(classId)
      .orderByChild('subject_id');
  final isGeneral = subjectId.isEmpty || subjectId == 'general';
  final queries = isGeneral
      ? [recordings.equalTo('general'), recordings.endAt('')]
      : [recordings.equalTo(subjectId)];

  return Stream.multi((controller) {
    final rowsByQuery = <int, List<Map<dynamic, dynamic>>>{};
    final subscriptions = [
      for (final (index, query) in queries.indexed)
        query.onValue.listen((event) {
          // The legacy range includes missing and empty subject IDs.
          rowsByQuery[index] = [
            for (final child in event.snapshot.children)
              if (child.value case final Map<dynamic, dynamic> data)
                if (!isGeneral ||
                    data['subject_id'] == null ||
                    data['subject_id'] == '' ||
                    data['subject_id'] == 'general')
                  {...data, 'key': child.key},
          ];
          if (rowsByQuery.length == queries.length) {
            controller.add(rowsByQuery.values.expand((rows) => rows).toList());
          }
        }, onError: controller.addError),
    ];
    controller.onCancel = () async {
      await Future.wait(subscriptions.map((sub) => sub.cancel()));
    };
  });
}
