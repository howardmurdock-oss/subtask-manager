import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/toy/public_toy_host.dart';
import '../../services/toy/toy_remote.dart';
import 'public_toy_section.dart';

/// The lobby while you're live on your page: who has your toy and for how
/// long, the people waiting, and the chat, with the chat taking the room.
class PublicToyLobbyView extends StatefulWidget {
  const PublicToyLobbyView({super.key, this.host, this.partners});

  final PublicToyHost? host;
  final ToyRemoteHost? partners;

  static Route<void> route({PublicToyHost? host}) =>
      MaterialPageRoute(builder: (_) => PublicToyLobbyView(host: host));

  static Future<void> open(BuildContext context, {PublicToyHost? host}) =>
      Navigator.of(context).push(route(host: host));

  @override
  State<PublicToyLobbyView> createState() => _PublicToyLobbyViewState();
}

class _PublicToyLobbyViewState extends State<PublicToyLobbyView> {
  late final PublicToyHost host = widget.host ?? PublicToyHost.instance;
  late final ToyRemoteHost partners = widget.partners ?? ToyRemoteHost.instance;

  /// Room left at the bottom for the banner a partner's control brings up,
  /// so it never sits over the chat box.
  static const double _bannerRoom = 88;

  @override
  void initState() {
    super.initState();
    // Told outside the build, since the banner rebuilds on hearing it.
    scheduleMicrotask(host.lobbyShown);
  }

  @override
  void dispose() {
    scheduleMicrotask(host.lobbyHidden);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Live on your page')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([host, partners]),
          builder: (context, _) {
            final theme = Theme.of(context);
            if (!host.live) {
              return Center(
                key: const Key('public-lobby-ended'),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.sensors_off_rounded, size: 40),
                    const SizedBox(height: 12),
                    const Text("You're not live right now.", textAlign: TextAlign.center),
                    const SizedBox(height: 4),
                    Text(
                      'Go live from your toy card on the main screen.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: theme.colorScheme.onSurface.withValues(alpha: 0.65)),
                    ),
                    const SizedBox(height: 16),
                    OutlinedButton(onPressed: () => Navigator.of(context).maybePop(), child: const Text('Back')),
                  ]),
                ),
              );
            }
            final height = MediaQuery.of(context).size.height;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(12, 8, 12, partners.controller != null ? _bannerRoom : 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // The session: as tall as it needs, but never more
                      // than about half the screen, so the chat stays usable.
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: height * 0.45),
                        child: SingleChildScrollView(child: PublicLiveSession(host: host)),
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: host.chatWho == PublicChatWho.off
                            ? Center(
                                key: const Key('public-lobby-chat-off'),
                                child: Text(
                                  'Chat is off. Choose who can talk in your toy settings.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: theme.colorScheme.onSurface.withValues(alpha: 0.65)),
                                ),
                              )
                            : PublicChatPanel(host: host, fill: true),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
