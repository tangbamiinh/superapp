import 'dart:convert';

import '../../models/skill_record.dart';
import 'skill.dart';
import 'skills_service.dart';

/// Applies one `skill_manage` tool call against the user's skill library.
class SkillManageTool {
  const SkillManageTool._();

  static const String name = 'skill_manage';
  static const int maxNameLength = 64;
  static const int maxDescriptionLength = 200;
  static final RegExp _namePattern = RegExp(r'^[a-z0-9][a-z0-9-]*$');

  static const String description =
      'Create or update a reusable skill in the skill library. A skill is a '
      'folder with a SKILL.md file. Use action=create to add a new skill from '
      'a name, description, and markdown body. Use action=patch to replace a '
      'unique text block in an existing SKILL.md. Use action=write_file to '
      'add a support file inside a skill folder. Use action=delete to remove '
      'a skill that the assistant created.';

  static Map<String, dynamic> get definition => {
    'type': 'function',
    'function': {
      'name': name,
      'description': description,
      'parameters': {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': ['create', 'patch', 'write_file', 'delete'],
            'description': 'Operation to run.',
          },
          'name': {
            'type': 'string',
            'description':
                'Skill name for create. Lowercase letters, digits, and '
                'hyphens only, max $maxNameLength characters.',
          },
          'description': {
            'type': 'string',
            'description':
                'One-line description for create, max '
                '$maxDescriptionLength characters.',
          },
          'body': {
            'type': 'string',
            'description': 'Markdown body for create, without frontmatter.',
          },
          'id': {
            'type': 'string',
            'description': 'Skill id for patch, write_file, and delete.',
          },
          'old_text': {
            'type': 'string',
            'description': 'Exact text to replace for patch.',
          },
          'new_text': {
            'type': 'string',
            'description': 'Replacement text for patch.',
          },
          'path': {
            'type': 'string',
            'description':
                'Relative support file path for write_file, e.g. '
                'references/notes.md.',
          },
          'content': {
            'type': 'string',
            'description': 'File content for write_file.',
          },
        },
        'required': ['action'],
      },
    },
  };

  static Future<String> run(
    SkillsService skills,
    Map<String, dynamic> args,
  ) async {
    try {
      final action = _string(args, 'action');
      switch (action) {
        case 'create':
          return await _create(skills, args);
        case 'patch':
          return await _patch(skills, args);
        case 'write_file':
          return await _writeFile(skills, args);
        case 'delete':
          return await _delete(skills, args);
        default:
          return _error('unknown action: $action');
      }
    } on FormatException catch (error) {
      return _error('${error.message}');
    } on StateError catch (error) {
      return _error(error.message);
    }
  }

  static Future<String> _create(
    SkillsService skills,
    Map<String, dynamic> args,
  ) async {
    final name = _string(args, 'name').trim();
    if (name.isEmpty) {
      return _error('name is required');
    }
    if (name.length > maxNameLength) {
      return _error('name is longer than $maxNameLength characters');
    }
    if (!_namePattern.hasMatch(name)) {
      return _error('name must use lowercase letters, digits, and hyphens');
    }
    final description = _string(args, 'description').trim().replaceAll(
      RegExp(r'\s+'),
      ' ',
    );
    if (description.isEmpty) {
      return _error('description is required');
    }
    if (description.length > maxDescriptionLength) {
      return _error(
        'description is longer than $maxDescriptionLength characters',
      );
    }
    final body = _string(args, 'body');
    if (body.trim().isEmpty) {
      return _error('body is required');
    }
    final skill = await skills.createAgentSkill(
      name: name,
      description: description,
      body: body,
    );
    return _result({
      'id': skill.record.id,
      'name': skill.name,
      'description': skill.description,
      'source': skill.record.source.name,
    });
  }

  static Future<String> _patch(
    SkillsService skills,
    Map<String, dynamic> args,
  ) async {
    final skill = _editable(skills, args);
    final target = _string(args, 'old_text');
    if (target.isEmpty) {
      return _error('old_text is required');
    }
    final replacement = _string(args, 'new_text');
    await skills.patchSkillBody(
      id: skill.record.id,
      oldText: target,
      newText: replacement,
    );
    return _result({'id': skill.record.id, 'name': skill.name});
  }

  static Future<String> _writeFile(
    SkillsService skills,
    Map<String, dynamic> args,
  ) async {
    final skill = _editable(skills, args);
    final path = _string(args, 'path');
    final content = _string(args, 'content');
    final written = await skills.writeSkillFile(
      id: skill.record.id,
      relativePath: path,
      content: content,
    );
    return _result({'id': skill.record.id, 'path': written});
  }

  static Future<String> _delete(
    SkillsService skills,
    Map<String, dynamic> args,
  ) async {
    final skill = _editable(skills, args);
    if (skill.record.source != SkillSource.agent) {
      return _error('delete is limited to skills created by the assistant');
    }
    await skills.delete(skill.record.id);
    return _result({'id': skill.record.id, 'deleted': true});
  }

  static Skill _editable(SkillsService skills, Map<String, dynamic> args) {
    final id = _string(args, 'id').trim();
    if (id.isEmpty) throw StateError('id is required');
    Skill? found;
    for (final skill in skills.skills) {
      if (skill.record.id == id) {
        found = skill;
        break;
      }
    }
    if (found == null) throw StateError('unknown skill: $id');
    if (found.record.source == SkillSource.bundled) {
      throw StateError('bundled skills are read-only');
    }
    return found;
  }

  static String _string(Map<String, dynamic> args, String key) {
    final value = args[key];
    return value == null ? '' : value.toString();
  }

  static String _result(Map<String, Object?> payload) {
    return jsonEncode({'ok': true, ...payload});
  }

  static String _error(String message) {
    return jsonEncode({'ok': false, 'error': message});
  }
}
