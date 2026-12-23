import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/extension_entity_store.dart';
import 'package:Kelivo/core/models/skill_record.dart';
import 'package:Kelivo/core/services/skills/skill_manage_tool.dart';
import 'package:Kelivo/core/services/skills/skills_service.dart';

Map<String, dynamic> _decode(String raw) {
  return jsonDecode(raw) as Map<String, dynamic>;
}

void main() {
  late AppDatabase database;
  late ExtensionEntityStore store;
  late Directory tmp;
  late SkillsService service;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    store = ExtensionEntityStore(database);
    await database.customSelect('SELECT 1;').getSingle();
    tmp = await Directory.systemTemp.createTemp('kelivo_skill_manage_');
    service = SkillsService(
      store: store,
      skillsDirectory: Directory(p.join(tmp.path, 'skills')),
    );
    await service.loaded;
  });

  tearDown(() async {
    service.dispose();
    await database.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('create adds an agent skill with frontmatter', () async {
    final result = _decode(
      await SkillManageTool.run(service, {
        'action': 'create',
        'name': 'release-checklist',
        'description': 'Run the release checklist: build, sign, tag.',
        'body': '## Steps\n\n1. Build the APK.\n',
      }),
    );

    expect(result['ok'], isTrue);
    expect(result['id'], 'release-checklist');
    expect(result['source'], 'agent');
    final skill = service.skills.single;
    expect(skill.record.source, SkillSource.agent);
    expect(skill.description, contains('release checklist'));
    final raw = await File(skill.skillMdPath).readAsString();
    expect(raw, contains('name: "release-checklist"'));
    expect(raw, contains('## Steps'));
  });

  test('create rejects bad names and long descriptions', () async {
    final badName = _decode(
      await SkillManageTool.run(service, {
        'action': 'create',
        'name': 'Release Checklist',
        'description': 'desc',
        'body': 'body',
      }),
    );
    expect(badName['ok'], isFalse);

    final longDescription = _decode(
      await SkillManageTool.run(service, {
        'action': 'create',
        'name': 'release-checklist',
        'description': 'x' * 201,
        'body': 'body',
      }),
    );
    expect(longDescription['ok'], isFalse);
    expect(service.skills, isEmpty);
  });

  test('patch replaces a unique block and rejects unknown text', () async {
    await SkillManageTool.run(service, {
      'action': 'create',
      'name': 'release-checklist',
      'description': 'Release steps',
      'body': 'step one\nstep two\n',
    });

    final patched = _decode(
      await SkillManageTool.run(service, {
        'action': 'patch',
        'id': 'release-checklist',
        'old_text': 'step two',
        'new_text': 'step two, then tag',
      }),
    );
    expect(patched['ok'], isTrue);
    expect(
      await File(service.skills.single.skillMdPath).readAsString(),
      contains('step two, then tag'),
    );

    final missing = _decode(
      await SkillManageTool.run(service, {
        'action': 'patch',
        'id': 'release-checklist',
        'old_text': 'step nine',
        'new_text': 'step ten',
      }),
    );
    expect(missing['ok'], isFalse);
  });

  test('write_file adds a support file and rejects traversal', () async {
    await SkillManageTool.run(service, {
      'action': 'create',
      'name': 'release-checklist',
      'description': 'Release steps',
      'body': 'step one\n',
    });

    final written = _decode(
      await SkillManageTool.run(service, {
        'action': 'write_file',
        'id': 'release-checklist',
        'path': 'references/notes.md',
        'content': 'notes\n',
      }),
    );
    expect(written['ok'], isTrue);
    expect(written['path'], 'references/notes.md');
    final dir = service.skills.single.dir;
    expect(
      await File(p.join(dir, 'references', 'notes.md')).readAsString(),
      'notes\n',
    );

    for (final path in ['../evil.md', '/etc/evil', 'SKILL.md', 'a//b']) {
      final rejected = _decode(
        await SkillManageTool.run(service, {
          'action': 'write_file',
          'id': 'release-checklist',
          'path': path,
          'content': 'x',
        }),
      );
      expect(rejected['ok'], isFalse, reason: path);
    }
  });

  test('delete removes an agent skill only', () async {
    await SkillManageTool.run(service, {
      'action': 'create',
      'name': 'temp-skill',
      'description': 'Temporary skill',
      'body': 'body',
    });

    final deleted = _decode(
      await SkillManageTool.run(service, {
        'action': 'delete',
        'id': 'temp-skill',
      }),
    );
    expect(deleted['ok'], isTrue);
    expect(service.skills, isEmpty);

    final imported = await service.importFromText(
      '---\nname: imported\ndescription: Imported skill\n---\nbody\n',
    );
    final blocked = _decode(
      await SkillManageTool.run(service, {
        'action': 'delete',
        'id': imported.record.id,
      }),
    );
    expect(blocked['ok'], isFalse);
    expect(service.skills, hasLength(1));
  });

  test('bundled skills are read-only', () async {
    final dir = Directory(p.join(service.skillsDirectory.path, 'bundled-one'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'SKILL.md')).writeAsString(
      '---\nname: bundled-one\ndescription: Bundled skill\n---\nbody\n',
    );
    final installedAt = DateTime.utc(2026, 1, 1);
    await store.upsert(
      ExtensionEntityStore.kindSkill,
      'bundled-one',
      SkillRecord(
        id: 'bundled-one',
        source: SkillSource.bundled,
        enabled: true,
        useCount: 0,
        installedAt: installedAt,
        updatedAt: installedAt,
      ).toJson(),
    );
    await service.rescan();

    final patched = _decode(
      await SkillManageTool.run(service, {
        'action': 'patch',
        'id': 'bundled-one',
        'old_text': 'body',
        'new_text': 'changed',
      }),
    );
    expect(patched['ok'], isFalse);
    expect(
      await File(p.join(dir.path, 'SKILL.md')).readAsString(),
      contains('body'),
    );
  });
}
