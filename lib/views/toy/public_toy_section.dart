import 'package:flutter/material.dart';

import '../../services/toy/public_toy_host.dart';

/// "m:ss" for what is left of a turn.
String publicTurnClock(Duration d) {
  if (d.isNegative) d = Duration.zero;
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return '$m:${s.toString().padLeft(2, '0')}';
}

String publicTurnLength(int secs) => secs % 60 == 0 ? '${secs ~/ 60} min' : '${secs}s';

/// Toy control from your public page: switching it on, the queue, and how
/// turns work. Lives in the toy sheet, under partner control.
class PublicToySection extends StatelessWidget {
  const PublicToySection({super.key, this.host});

  final PublicToyHost? host;

  @override
  Widget build(BuildContext context) {
    final host = this.host ?? PublicToyHost.instance;
    return ListenableBuilder(
      listenable: host,
      builder: (context, _) {
        final theme = Theme.of(context);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _heading(theme, 'CONTROL FROM YOUR PUBLIC PAGE'),
            if (!host.hasProfile)
              _hint(theme, 'Make your public page first (Chastity Timer, then Your page). Visitors to it can then take turns controlling your toy.')
            else ...[
              SwitchListTile(
                key: const Key('public-toy-live'),
                contentPadding: EdgeInsets.zero,
                title: const Text("Let visitors to your page control your toy"),
                subtitle: const Text('They queue up and take turns. Turns itself off when you close the app.'),
                value: host.live,
                onChanged: host.setLive,
              ),
              if (host.live) ..._liveParts(context, theme, host),
              const SizedBox(height: 8),
              _settings(context, theme, host),
            ],
          ],
        );
      },
    );
  }

  List<Widget> _liveParts(BuildContext context, ThemeData theme, PublicToyHost host) {
    final turn = host.turn;
    final now = DateTime.now();
    String? holdText = switch (host.hold) {
      'owner' => 'Paused. The turn clock has stopped.',
      'partner' => 'A partner of yours has taken over. The turn clock has stopped.',
      'away' => 'Reconnecting…',
      _ => null,
    };
    if (!host.connected) holdText = 'Connecting…';

    String turnText(PublicTurn t) {
      final grace = t.graceEndsAt;
      if (grace != null) return 'Someone is waiting: hands over in ${publicTurnClock(grace.difference(now))}';
      final left = t.endsAt.difference(now);
      if (left.isNegative) return host.waiting.isEmpty ? 'Turn over; keeps control until someone joins' : 'Turn over';
      return '${publicTurnClock(left)} left';
    }

    return [
      Card(
        key: const Key('public-toy-turn'),
        color: theme.colorScheme.primary.withValues(alpha: 0.10),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (holdText != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(holdText, style: TextStyle(color: theme.colorScheme.primary, fontWeight: FontWeight.w600)),
                ),
              if (turn == null)
                const Text('Nobody in control. The first person to join the queue gets the controls.')
              else ...[
                Row(children: [
                  const Icon(Icons.sensors_rounded, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${turn.member.label} is in control${turn.member.partner ? ' (your partner)' : ''}',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ]),
                if (!turn.member.showName && turn.member.name != null)
                  _hint(theme, 'Shown as Anonymous on your page.'),
                Text(turnText(turn), key: const Key('public-toy-time')),
              ],
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.end,
                children: [
                  if (turn != null)
                    OutlinedButton(key: const Key('public-toy-skip'), onPressed: host.skip, child: const Text('Skip')),
                  if (turn != null)
                    OutlinedButton(
                      key: const Key('public-toy-block'),
                      onPressed: () => _confirmBlock(context, host, turn.member),
                      child: const Text('Block'),
                    ),
                  OutlinedButton(
                    key: const Key('public-toy-pause'),
                    onPressed: () => host.setPaused(!host.paused),
                    child: Text(host.paused ? 'Resume' : 'Pause'),
                  ),
                  FilledButton(
                    key: const Key('public-toy-end'),
                    style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
                    onPressed: () => host.setLive(false),
                    child: const Text('End session'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      if (host.waiting.isNotEmpty) ...[
        const SizedBox(height: 6),
        Text('Waiting (${host.waiting.length})', style: const TextStyle(fontWeight: FontWeight.w600)),
        for (final (i, m) in host.waiting.indexed)
          ListTile(
            key: Key('public-toy-waiting-$i'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: CircleAvatar(radius: 12, child: Text('${i + 1}', style: const TextStyle(fontSize: 11))),
            title: Text(m.label),
            subtitle: Text([
              if (m.partner) 'Your partner',
              if (!m.showName && m.name != null) 'Anonymous on your page',
              if (!m.connected) 'Page closed',
            ].join(' · ')),
            trailing: PopupMenuButton<String>(
              onSelected: (v) => v == 'block' ? _confirmBlock(context, host, m) : host.removeFromQueue(m),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'remove', child: Text('Take out of the queue')),
                PopupMenuItem(value: 'block', child: Text('Block for this session')),
              ],
            ),
          ),
      ] else
        _hint(theme, 'Nobody is waiting.'),
    ];
  }

  Future<void> _confirmBlock(BuildContext context, PublicToyHost host, PublicQueueMember m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Block ${m.label}?'),
        content: const Text('They leave the queue and cannot join again until this session ends.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Block')),
        ],
      ),
    );
    if (ok == true) host.block(m);
  }

  Widget _settings(BuildContext context, ThemeData theme, PublicToyHost host) {
    final custom = !publicTurnChoices.contains(host.turnSecs);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('Each turn lasts'),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final secs in publicTurnChoices)
              ChoiceChip(
                key: Key('public-toy-turn-$secs'),
                label: Text(publicTurnLength(secs)),
                selected: host.turnSecs == secs,
                onSelected: (_) => host.setTurnSecs(secs),
              ),
            ChoiceChip(
              key: const Key('public-toy-turn-custom'),
              label: Text(custom ? 'Custom: ${publicTurnLength(host.turnSecs)}' : 'Custom'),
              selected: custom,
              onSelected: (_) => _customTurn(context, host),
            ),
          ],
        ),
        SwitchListTile(
          key: const Key('public-toy-keep'),
          contentPadding: EdgeInsets.zero,
          title: const Text("Keep control while nobody's waiting"),
          subtitle: const Text('A turn that runs out carries on until someone joins the queue; they get the controls 30 seconds later.'),
          value: host.keepWhenIdle,
          onChanged: host.setKeepWhenIdle,
        ),
        Row(children: [
          const Expanded(child: Text('Visitors may go up to')),
          Text('${host.cap}/20', style: const TextStyle(fontWeight: FontWeight.bold)),
        ]),
        Slider(
          key: const Key('public-toy-cap'),
          value: host.cap.toDouble(),
          min: 1,
          max: 20,
          divisions: 19,
          onChanged: (v) => host.setCap(v.round()),
        ),
        SwitchListTile(
          key: const Key('public-toy-override'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Partners can skip the queue'),
          subtitle: const Text(
              'A partner you allow to control your toy takes over at once, pausing the visitor\'s turn. Off: they join the queue like everyone else.'),
          value: host.partnerOverride,
          onChanged: host.setPartnerOverride,
        ),
        SwitchListTile(
          key: const Key('public-toy-show-toys'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Show my toys on my page'),
          subtitle: Text(host.toys.isEmpty
              ? 'Visitors see which toys you have and whether one is connected. Off: it just says offline.'
              : 'Visitors see ${host.toys.join(', ')} and whether it is connected. Off: it just says offline.'),
          value: host.showToys,
          onChanged: host.setShowToys,
        ),
      ],
    );
  }

  Future<void> _customTurn(BuildContext context, PublicToyHost host) async {
    final controller = TextEditingController(text: '${(host.turnSecs / 60).round()}');
    final minutes = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Turn length'),
        content: TextField(
          key: const Key('public-toy-custom-minutes'),
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(suffixText: 'minutes', helperText: '1 to 60'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, int.tryParse(controller.text.trim())),
            child: const Text('Set'),
          ),
        ],
      ),
    );
    if (minutes != null) await host.setTurnSecs(minutes.clamp(1, 60) * 60);
  }

  Widget _heading(ThemeData theme, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(
          text,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 1.1, color: theme.colorScheme.primary),
        ),
      );

  Widget _hint(ThemeData theme, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(text, style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurface.withValues(alpha: 0.65))),
      );
}
