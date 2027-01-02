import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../agent/gerald_context_service.dart';
import '../agent/skill_index_service.dart';
import '../voice/meta_model_client.dart';
import '../voice/voice_conversation_controller.dart';

/// Shared cyan accent of the control-center design language.
const Color kPanelAccent = Color(0xFF65E8FF);

const TextStyle _kBody = TextStyle(color: Color(0xFFEAF6FF), fontSize: 12);
const TextStyle _kDim = TextStyle(color: Color(0xFF9FB3C8), fontSize: 11);
const TextStyle _kTitle = TextStyle(
  color: Color(0xFFEAF6FF),
  fontSize: 14,
  fontWeight: FontWeight.w800,
);

InputDecoration panelInputDecoration(String hint) {
  return InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: Color(0xFF56687E), fontSize: 11),
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    filled: true,
    fillColor: const Color(0x33161D2B),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: Color(0x3359E1FF)),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: Color(0x3359E1FF)),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: kPanelAccent),
    ),
  );
}

Widget panelHeader(String title, String subtitle) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: _kTitle),
      const SizedBox(height: 2),
      Text(subtitle, style: _kDim),
      const SizedBox(height: 10),
    ],
  );
}

/// One skill entry in the library: either a folder skill (`<name>/SKILL.md`)
/// or a single-file skill (`<name>.md`).
class SkillEntry {
  const SkillEntry({required this.name, required this.file});

  final String name;
  final File file;
}

/// Resolves the skill library root the same way the voice pipeline does.
String? skillsRootDirectory() {
  final service = SkillIndexService();
  return service.rootDirectory;
}

/// Lists every skill in [root], folder skills first, then single files.
List<SkillEntry> listSkillEntries(String root) {
  final dir = Directory(root);
  if (!dir.existsSync()) return const [];
  final entries = <SkillEntry>[];
  for (final entity in dir.listSync()..sort((a, b) => a.path.compareTo(b.path))) {
    if (entity is Directory) {
      final skillFile = File('${entity.path}/SKILL.md');
      if (skillFile.existsSync()) {
        final name = entity.path.split(Platform.pathSeparator).last;
        entries.add(SkillEntry(name: name, file: skillFile));
      }
    } else if (entity is File && entity.path.endsWith('.md')) {
      final name = entity.path
          .split(Platform.pathSeparator)
          .last
          .replaceAll(RegExp(r'\.md$'), '');
      entries.add(SkillEntry(name: name, file: entity));
    }
  }
  return entries;
}

/// Skills tab: browse, edit in place, and create skills — by hand or with the
/// configured AI provider writing the procedure for you.
class SkillsTab extends StatefulWidget {
  const SkillsTab({super.key, required this.controller});

  final VoiceConversationController controller;

  @override
  State<SkillsTab> createState() => _SkillsTabState();
}

class _SkillsTabState extends State<SkillsTab> {
  final TextEditingController _newTitle = TextEditingController();
  final TextEditingController _newDescription = TextEditingController();
  final TextEditingController _editor = TextEditingController();

  List<SkillEntry> _skills = const [];
  SkillEntry? _selected;
  bool _generating = false;
  String _message = '';
  String? _root;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _newTitle.dispose();
    _newDescription.dispose();
    _editor.dispose();
    super.dispose();
  }

  void _refresh() {
    final root = skillsRootDirectory();
    final skills = root == null ? const <SkillEntry>[] : listSkillEntries(root);
    setState(() {
      _root = root;
      _skills = skills;
      if (_selected != null &&
          !skills.any((entry) => entry.name == _selected!.name)) {
        _selected = null;
      }
    });
  }

  void _select(SkillEntry entry) {
    try {
      _editor.text = entry.file.readAsStringSync();
      setState(() {
        _selected = entry;
        _message = '';
      });
    } catch (error) {
      setState(() => _message = 'Could not read ${entry.name}: $error');
    }
  }

  void _saveSelected() {
    final selected = _selected;
    if (selected == null) return;
    try {
      selected.file.writeAsStringSync(_editor.text, flush: true);
      setState(() => _message = 'Saved ${selected.name}.');
    } catch (error) {
      setState(() => _message = 'Save failed: $error');
    }
  }

  String _slugify(String title) {
    final slug = title
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return slug.isEmpty ? 'skill' : slug;
  }

  Future<void> _generateWithAi() async {
    final title = _newTitle.text.trim();
    final description = _newDescription.text.trim();
    if (title.isEmpty || description.isEmpty) {
      setState(() => _message = 'Enter both a title and a description first.');
      return;
    }
    final root = _root;
    if (root == null) {
      setState(() => _message = 'Skill library folder not found.');
      return;
    }
    setState(() {
      _generating = true;
      _message = 'Generating…';
    });
    try {
      final settings = widget.controller.settings;
      final result = await widget.controller.providerAdapter.completeTurn(
        apiKey: '',
        model: '',
        reasoningEffort: settings.reasoningEffort,
        messages: <VoiceChatMessage>[
          VoiceChatMessage(
            role: 'user',
            content: 'Write a reusable procedure skill document in markdown '
                'for an AI desktop agent. Title: "$title". What it should do: '
                '$description\n\nFormat rules: start with "# $title", then a '
                'one-line purpose, then numbered procedure steps the agent can '
                'follow exactly, then a pitfalls section. Be concrete and '
                'short. Output ONLY the markdown document, no commentary.',
          ),
        ],
        tools: const [],
      );
      final content = result.content.trim();
      if (content.isEmpty) {
        setState(() => _message = 'The provider returned an empty skill.');
        return;
      }
      final slug = _slugify(title);
      final dir = Directory('$root/$slug')..createSync(recursive: true);
      final file = File('${dir.path}/SKILL.md');
      file.writeAsStringSync('$content\n', flush: true);
      _refresh();
      final created = _skills.where((entry) => entry.name == slug).firstOrNull;
      if (created != null) _select(created);
      setState(() => _message = 'Generated skill "$slug" - review and save.');
    } catch (error) {
      setState(() => _message = 'Generation failed: $error');
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  void _createEmpty() {
    final title = _newTitle.text.trim();
    final root = _root;
    if (title.isEmpty || root == null) {
      setState(() => _message = 'Enter a title first.');
      return;
    }
    final slug = _slugify(title);
    final dir = Directory('$root/$slug')..createSync(recursive: true);
    final file = File('${dir.path}/SKILL.md');
    if (!file.existsSync()) {
      file.writeAsStringSync(
        '# $title\n\nOne-line purpose.\n\n## Procedure\n\n1. First step.\n\n'
        '## Pitfalls\n\n- What commonly goes wrong.\n',
        flush: true,
      );
    }
    _refresh();
    final created = _skills.where((entry) => entry.name == slug).firstOrNull;
    if (created != null) _select(created);
    setState(() => _message = 'Created "$slug" - edit it on the right.');
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 220,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              panelHeader('Skills', '${_skills.length} in the library'),
              Expanded(
                child: _skills.isEmpty
                    ? const Text('No skills yet - create one below.',
                        style: _kDim)
                    : ListView.builder(
                        itemCount: _skills.length,
                        itemBuilder: (context, index) {
                          final entry = _skills[index];
                          final active = entry.name == _selected?.name;
                          return InkWell(
                            onTap: () => _select(entry),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 7),
                              decoration: BoxDecoration(
                                color: active
                                    ? const Color(0x3359E1FF)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                entry.name,
                                style: _kBody.copyWith(
                                  color: active
                                      ? kPanelAccent
                                      : const Color(0xFFEAF6FF),
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          );
                        },
                      ),
              ),
              const Divider(color: Color(0x3359E1FF), height: 18),
              TextField(
                controller: _newTitle,
                style: _kBody,
                decoration: panelInputDecoration('New skill title'),
              ),
              const SizedBox(height: 6),
              TextField(
                controller: _newDescription,
                style: _kBody,
                maxLines: 3,
                minLines: 2,
                decoration:
                    panelInputDecoration('Describe what the skill should do'),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _generating ? null : _generateWithAi,
                      icon: const Icon(Icons.auto_awesome, size: 15),
                      label: Text(
                        _generating ? 'Generating…' : 'Generate',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  TextButton(
                    onPressed: _createEmpty,
                    child: const Text('Blank', style: TextStyle(fontSize: 11)),
                  ),
                ],
              ),
            ],
          ),
        ),
        Container(
          width: 1,
          margin: const EdgeInsets.symmetric(horizontal: 12),
          color: const Color(0x3359E1FF),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              panelHeader(
                _selected == null ? 'Editor' : 'Edit: ${_selected!.name}',
                _selected == null
                    ? 'Pick a skill on the left to read and edit it.'
                    : _selected!.file.path,
              ),
              Expanded(
                child: _selected == null
                    ? const Center(
                        child: Text('Nothing selected.', style: _kDim),
                      )
                    : TextField(
                        controller: _editor,
                        style: _kBody.copyWith(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          height: 1.35,
                        ),
                        maxLines: null,
                        expands: true,
                        textAlignVertical: TextAlignVertical.top,
                        decoration: panelInputDecoration(''),
                      ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  if (_selected != null)
                    FilledButton.icon(
                      onPressed: _saveSelected,
                      icon: const Icon(Icons.save_rounded, size: 15),
                      label: const Text('Save', style: TextStyle(fontSize: 11)),
                    ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _message,
                      style: TextStyle(
                        color: _message.startsWith('Saved') ||
                                _message.startsWith('Generated') ||
                                _message.startsWith('Created')
                            ? const Color(0xFF8EF0AE)
                            : const Color(0xFFFFAAB7),
                        fontSize: 10.5,
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 2,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Shared file-viewer tab for memory and history: file list on the left,
/// read-only content on the right. Reads exactly the files the python
/// memory tools write, never anything else.
class ContextFilesTab extends StatefulWidget {
  const ContextFilesTab({
    super.key,
    required this.title,
    required this.subtitle,
    required this.includeFile,
  });

  final String title;
  final String subtitle;

  /// Which files inside the context folder belong to this view.
  final bool Function(String fileName) includeFile;

  @override
  State<ContextFilesTab> createState() => _ContextFilesTabState();
}

class _ContextFilesTabState extends State<ContextFilesTab> {
  List<File> _files = const [];
  File? _selected;
  String _content = '';
  String? _root;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _refresh() {
    final service = GeraldContextService();
    final root = service.rootDirectory;
    final files = <File>[];
    if (root != null) {
      final dir = Directory(root);
      if (dir.existsSync()) {
        for (final entity in dir.listSync()) {
          if (entity is File &&
              entity.path.endsWith('.md') &&
              widget.includeFile(
                  entity.path.split(Platform.pathSeparator).last)) {
            files.add(entity);
          }
        }
        files.sort((a, b) => b.path.compareTo(a.path));
      }
    }
    setState(() {
      _root = root;
      _files = files;
    });
  }

  void _select(File file) {
    try {
      setState(() {
        _selected = file;
        _content = file.readAsStringSync();
      });
    } catch (error) {
      setState(() {
        _selected = file;
        _content = 'Could not read file: $error';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: 190,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              panelHeader(widget.title, widget.subtitle),
              Expanded(
                child: _files.isEmpty
                    ? Text(
                        _root == null
                            ? 'Context folder not found yet.'
                            : 'Nothing written here yet.',
                        style: _kDim,
                      )
                    : ListView.builder(
                        itemCount: _files.length,
                        itemBuilder: (context, index) {
                          final file = _files[index];
                          final name =
                              file.path.split(Platform.pathSeparator).last;
                          final active = file.path == _selected?.path;
                          return InkWell(
                            onTap: () => _select(file),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 7),
                              decoration: BoxDecoration(
                                color: active
                                    ? const Color(0x3359E1FF)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                name,
                                style: _kBody.copyWith(
                                  color: active
                                      ? kPanelAccent
                                      : const Color(0xFFEAF6FF),
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          );
                        },
                      ),
              ),
              TextButton.icon(
                onPressed: _refresh,
                icon: const Icon(Icons.refresh, size: 14),
                label: const Text('Refresh', style: TextStyle(fontSize: 11)),
              ),
            ],
          ),
        ),
        Container(
          width: 1,
          margin: const EdgeInsets.symmetric(horizontal: 12),
          color: const Color(0x3359E1FF),
        ),
        Expanded(
          child: _selected == null
              ? const Center(
                  child: Text('Pick a file on the left.', style: _kDim),
                )
              : SingleChildScrollView(
                  child: SelectableText(
                    _content,
                    style: _kBody.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      height: 1.4,
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

/// Memory tab: the CURRENT digest plus any memory notes.
class MemoryTab extends StatelessWidget {
  const MemoryTab({super.key});

  @override
  Widget build(BuildContext context) {
    return ContextFilesTab(
      title: 'Memory',
      subtitle: 'What Gerald remembers right now',
      includeFile: (name) => name == GeraldContextService.kCurrentFileName,
    );
  }
}

/// History tab: the append-only daily turn logs.
class HistoryTab extends StatelessWidget {
  const HistoryTab({super.key});

  @override
  Widget build(BuildContext context) {
    return ContextFilesTab(
      title: 'History',
      subtitle: 'Daily logs of past turns, newest first',
      includeFile: (name) => RegExp(r'^\d{4}-\d{2}-\d{2}\.md$').hasMatch(name),
    );
  }
}
