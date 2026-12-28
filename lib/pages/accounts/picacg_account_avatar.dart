import 'package:picakeep/foundation/app.dart';
import 'package:flutter/material.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/network/picacg_network/models.dart';

class PicacgAccountAvatar extends StatelessWidget {
  const PicacgAccountAvatar({super.key, required this.profile});
  final PicacgProfile profile;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
      valueListenable: App.displaySettingsVersion,
      builder: (_, __, ___) => ListTile(
            title: Text(profile.name),
            leading: SizedBox(
                width: 56,
                height: 56,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    ClipOval(
                        child: Image.network(profile.avatarUrl,
                            width: 44,
                            height: 44,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) =>
                                const CircleAvatar(child: Icon(Icons.person)))),
                    if (appdata.settings[5] == '1' &&
                        (profile.frameUrl?.isNotEmpty ?? false))
                      Image.network(profile.frameUrl!,
                          width: 56,
                          height: 56,
                          errorBuilder: (_, __, ___) =>
                              const SizedBox.shrink()),
                  ],
                )),
          ));
}
