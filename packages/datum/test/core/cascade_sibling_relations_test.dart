/// Two relations of one entity to the SAME child type, by different keys:
///
///   Person ─ hasMany(cascade) → Note   (via authorId)
///   Person ─ hasMany(setNull) → Note   (via reviewerId)
library;

import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

import '../mocks/mock_adapters.dart';

final _epoch = DateTime.utc(2026, 1, 1);
const _u = 'u1';

class Person extends RelationalDatumEntity with MemoizedRelations {
  Person(this.id);

  @override
  final String id;
  @override
  String get userId => _u;
  @override
  DateTime get createdAt => _epoch;
  @override
  DateTime get modifiedAt => _epoch;
  @override
  int get version => 1;
  @override
  bool get isDeleted => false;

  static final authoredRel = DatumRelationSpec<Person, Note>.hasMany('authored', foreignKey: Note.authorIdField, cascadeDelete: CascadeDeleteBehavior.cascade);
  static final reviewingRel = DatumRelationSpec<Person, Note>.hasMany('reviewing', foreignKey: Note.reviewerIdField, cascadeDelete: CascadeDeleteBehavior.setNull);

  factory Person.fromMap(Map<String, dynamic> map) => Person(map['id'] as String);

  @override
  Map<String, dynamic> toDatumMap({MapTarget target = MapTarget.local}) =>
      {'id': id, 'userId': userId, 'createdAt': createdAt.toIso8601String(), 'modifiedAt': modifiedAt.toIso8601String(), 'version': version, 'isDeleted': isDeleted};

  @override
  Person copyWith({DateTime? modifiedAt, int? version, bool? isDeleted}) => Person(id);

  @override
  Map<String, Relation> buildRelations() => datumRelationsFor(this, [authoredRel, reviewingRel]);
}

class Note extends RelationalDatumEntity with MemoizedRelations {
  Note(this.id, {required this.authorId, this.reviewerId});

  @override
  final String id;
  final String authorId;
  final String? reviewerId;
  @override
  String get userId => _u;
  @override
  DateTime get createdAt => _epoch;
  @override
  DateTime get modifiedAt => _epoch;
  @override
  int get version => 1;
  @override
  bool get isDeleted => false;

  static final authorIdField = DatumFieldSpec<Note, String>('authorId', getter: (n) => n.authorId);
  static final reviewerIdField = DatumFieldSpec<Note, String>('reviewerId', getter: (n) => n.reviewerId ?? '');

  factory Note.fromMap(Map<String, dynamic> map) => Note(map['id'] as String, authorId: map['authorId'] as String, reviewerId: map['reviewerId'] as String?);

  @override
  Map<String, dynamic> toDatumMap({MapTarget target = MapTarget.local}) => {
        'id': id,
        'userId': userId,
        'authorId': authorId,
        'reviewerId': reviewerId,
        'createdAt': createdAt.toIso8601String(),
        'modifiedAt': modifiedAt.toIso8601String(),
        'version': version,
        'isDeleted': isDeleted,
      };

  @override
  Note copyWith({DateTime? modifiedAt, int? version, bool? isDeleted}) => Note(id, authorId: authorId, reviewerId: reviewerId);

  @override
  Map<String, Relation> buildRelations() => const {};
}

void main() {
  test('deleting a person deletes the notes they wrote and frees the ones they review: each relation finds its own rows', () async {
    Datum.resetForTesting();
    final datum = (await Datum.initialize(
      config: const DatumConfig(enableLogging: false, autoStartSync: false),
      connectivityChecker: TestConnectivityChecker(),
      registrations: [
        DatumRegistration<Person>(localAdapter: MockLocalAdapter<Person>(fromJson: Person.fromMap), remoteAdapter: MockRemoteAdapter<Person>(fromJson: Person.fromMap)),
        DatumRegistration<Note>(localAdapter: MockLocalAdapter<Note>(fromJson: Note.fromMap), remoteAdapter: MockRemoteAdapter<Note>(fromJson: Note.fromMap)),
      ],
    ))
        .fold((error, _) => throw error, (datum) => datum);
    addTearDown(() async {
      await datum.dispose();
      Datum.resetForTesting();
    });
    final people = Datum.manager<Person>(), notes = Datum.manager<Note>();
    await people.saveMany(items: [Person('ann'), Person('bob')], userId: _u);
    await notes.saveMany(items: [
      Note('ann-wrote', authorId: 'ann', reviewerId: 'bob'),
      Note('ann-wrote-and-reviews', authorId: 'ann', reviewerId: 'ann'),
      Note('ann-reviews', authorId: 'bob', reviewerId: 'ann'),
      Note('ann-reviews-too', authorId: 'bob', reviewerId: 'ann'),
      Note('not-anns', authorId: 'bob'),
    ], userId: _u);

    // An edit of an entity that leaves `diff` to the default queues one update.
    final queuedBefore = await notes.getPendingCount(_u);
    await notes.push(item: Note('not-anns', authorId: 'bob', reviewerId: 'bob'), userId: _u);
    expect((await notes.read('not-anns', userId: _u))?.reviewerId, 'bob');
    await notes.push(item: Note('not-anns', authorId: 'bob', reviewerId: 'bob'), userId: _u);
    expect(await notes.getPendingCount(_u), queuedBefore + 1, reason: 'saving it again unchanged queues nothing');
    await notes.push(item: Note('not-anns', authorId: 'bob'), userId: _u);

    final result = await people.cascadeDelete(id: 'ann', userId: _u);

    expect(result.success, isTrue, reason: result.errors.join('; '));
    expect(result.deletedEntities[Person]?.map((e) => e.id), ['ann']);
    expect(result.deletedEntities[Note]?.map((e) => e.id).toSet(), {'ann-wrote', 'ann-wrote-and-reviews'}, reason: 'only what Ann wrote is deleted');
    expect(result.totalDeleted, 3);
    expect(await people.read('ann', userId: _u), isNull);
    expect(await people.read('bob', userId: _u), isNotNull);
    expect(await notes.read('ann-wrote', userId: _u), isNull);
    expect(await notes.read('ann-wrote-and-reviews', userId: _u), isNull);
    for (final id in ['ann-reviews', 'ann-reviews-too']) {
      final kept = await notes.read(id, userId: _u);
      expect(kept?.authorId, 'bob', reason: '$id is Bob\'s: it stays');
      expect(kept?.reviewerId, isNull, reason: '$id no longer points at a deleted reviewer');
    }
    expect((await notes.read('not-anns', userId: _u))?.reviewerId, isNull);
    expect(await notes.readAll(userId: _u), hasLength(3));

    // Bob wrote what is left: deleting him deletes it, with nothing to free.
    final second = await people.cascadeDelete(id: 'bob', userId: _u);
    expect(second.success, isTrue, reason: second.errors.join('; '));
    expect(second.deletedEntities[Note]?.map((e) => e.id).toSet(), {'ann-reviews', 'ann-reviews-too', 'not-anns'});
    expect(await notes.readAll(userId: _u), isEmpty);
    expect(await people.readAll(userId: _u), isEmpty);
  });
}
