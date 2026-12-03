import 'package:flutter/material.dart';

import '../core/protocol/event_factory.dart';
import '../core/protocol/roles.dart';
import '../core/settings/app_settings.dart';
import 'theme.dart';
import 'widgets/format.dart';

/// Human resolution of concurrent, disagreeing triage assessments (PS-004/PS-007).
/// Requires the RESOLVE_DIVERGENCE capability and a sign-off note; records a signed
/// DIVERGENCE_RESOLVED event that causally supersedes the conflicting assessments.
class DivergenceResolutionDialog extends StatefulWidget {
  final String patientId;
  final Map<String, dynamic> divergenceFlag;
  final VoidCallback onResolved;
  final EventFactory? factory;

  const DivergenceResolutionDialog({
    super.key,
    required this.patientId,
    required this.divergenceFlag,
    required this.onResolved,
    this.factory,
  });

  @override
  State<DivergenceResolutionDialog> createState() => _DivergenceResolutionDialogState();
}

class _DivergenceResolutionDialogState extends State<DivergenceResolutionDialog> {
  String? _selected;
  final _note = TextEditingController();
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_selected == null) return setState(() => _error = 'Choose the agreed category');
    if (_note.text.trim().length < 5) return setState(() => _error = 'A sign-off note explaining the decision is required');
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await (widget.factory ?? EventFactory()).record(
        entityId: widget.patientId,
        eventType: 'DIVERGENCE_RESOLVED',
        payload: {
          'flag_id': widget.divergenceFlag['flag_id'],
          'resolved_category': _selected,
          'clinician_signoff_note': _note.text.trim(),
          'supersedes_event_ids': widget.divergenceFlag['conflicting_event_ids'] ?? [],
        },
      );
      widget.onResolved();
      if (mounted) Navigator.pop(context, true);
    } on EventAuthorizationException catch (e) {
      setState(() {
        _saving = false;
        _error = e.message;
      });
    } catch (e) {
      setState(() {
        _saving = false;
        _error = 'Could not save resolution (${e.runtimeType})';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final assessments = (widget.divergenceFlag['assessments'] as List?)?.cast<Map>() ?? const [];
    final canResolve = roleCan(AppSettings().role, 'RESOLVE_DIVERGENCE');
    return AlertDialog(
      backgroundColor: TacticalTheme.surface,
      title: Text('RESOLVE TRIAGE CONFLICT (${widget.divergenceFlag['severity'] ?? 'WARNING'})',
          style: const TextStyle(color: TacticalTheme.triageConflict, fontSize: 15)),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('These assessments were made concurrently and disagree:',
              style: TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
          const SizedBox(height: 8),
          for (final a in assessments)
            Card(
              color: TacticalTheme.surfaceVariant,
              child: ListTile(
                dense: true,
                leading: CircleAvatar(radius: 7, backgroundColor: TacticalTheme.getTriageColor('${a['category']}')),
                title: Text('${a['category']} by ${shortNodeId(a['actor_id']?.toString())}',
                    style: const TextStyle(color: Colors.white)),
                subtitle: Text('${a['rationale'] ?? ''}\n${formatLocalDateTime(a['occurred_at_utc']?.toString())}',
                    style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
              ),
            ),
          const SizedBox(height: 8),
          if (!canResolve)
            Text('Your role (${roleLabel(AppSettings().role)}) cannot resolve conflicts. Ask a medical responder or coordinator.',
                style: const TextStyle(color: TacticalTheme.triageRed, fontSize: 12))
          else ...[
            Wrap(spacing: 6, children: [
              for (final c in ['RED', 'YELLOW', 'GREEN', 'BLACK'])
                ChoiceChip(
                  label: Text(c),
                  selected: _selected == c,
                  selectedColor: TacticalTheme.getTriageColor(c).withValues(alpha: 0.4),
                  onSelected: (_) => setState(() => _selected = c),
                ),
            ]),
            TextField(
              key: const Key('resolve_note'),
              controller: _note,
              maxLines: 2,
              decoration: const InputDecoration(labelText: 'Sign-off note (required)'),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: const TextStyle(color: TacticalTheme.triageRed, fontSize: 12)),
            ),
        ]),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.pop(context, false), child: const Text('CANCEL')),
        if (canResolve)
          ElevatedButton(
            key: const Key('resolve_submit'),
            onPressed: _saving ? null : _save,
            child: const Text('COMMIT RESOLUTION'),
          ),
      ],
    );
  }
}
