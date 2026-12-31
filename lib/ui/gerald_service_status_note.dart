import 'package:material_ui/material_ui.dart';

/// Static, non-interactive note shown at the bottom of the hidden settings
/// panel (`Ctrl+1`) about the two background services the user may need to
/// pair or inspect:
///
/// * the **browser bridge** — connects to the Gerald extension installed in
///   the user's current/default browser. A one-time guided unpacked install
///   plus token paste is required because Chrome does not allow silent
///   extension installation into a normal profile; the automatic Browser Setup
///   helper (or `browser_setup`) walks through it, and a Gerald-managed profile
///   is only used when `GERALD_BROWSER_TARGET=managed`;
/// * the **daily context folder** — `Documents/Gerald Context`.
///
/// It deliberately carries **no secret and no page content**: the bridge
/// pairing token lives only in the user-local token file and in the
/// extension's own storage, and is never shown here or spoken by the model.
/// The overlay itself stays model-only; this widget is reachable only while
/// the settings panel is open.
class GeraldServiceStatusNote extends StatelessWidget {
  const GeraldServiceStatusNote({
    super.key,
    this.tokenFilePath =
        r'%LOCALAPPDATA%\Gerald\browser_bridge\token.txt',
    this.contextFolder = r'Documents\Gerald Context',
  });

  /// Where the daemon writes the pairing token, shown as a hint only.
  final String tokenFilePath;

  /// Daily memory folder shipped next to the user's Documents.
  final String contextFolder;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0x66101926),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x334E6B86)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.extension_outlined,
                size: 13,
                color: Color(0xFF65E8FF),
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Browser bridge (your current browser)',
                  style: TextStyle(
                    color: Color(0xFF9FB3C8),
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Gerald connects to the Gerald extension installed in your current '
            'default browser (Chrome or Edge). One-time manual setup is '
            'required because Chrome does not allow silent extension '
            'installation: load browser_extension/ unpacked in Chrome or Edge '
            'and paste the local token file into the popup once. The '
            'automatic Browser Setup helper (also browser_setup) opens '
            'chrome://extensions, copies the extension folder path and opens '
            'the token file; set GERALD_BROWSER_SETUP_ASSIST=0 to suppress '
            'that auto-open. A Gerald-managed profile is only used with '
            'GERALD_BROWSER_TARGET=managed. Token file: $tokenFilePath',
            style: const TextStyle(
              color: Color(0xFF7D93AA),
              fontSize: 10.5,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Icon(
                Icons.history_edu_rounded,
                size: 13,
                color: Color(0xFFC99BFF),
              ),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Daily context memory',
                  style: TextStyle(
                    color: Color(0xFF9FB3C8),
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Gerald appends a redacted daily log to $contextFolder '
            '(one YYYY-MM-DD.md per day) and reuses CURRENT.md as bounded '
            'context. Raw page or tool output is never stored.',
            style: const TextStyle(
              color: Color(0xFF7D93AA),
              fontSize: 10.5,
              height: 1.3,
            ),
          ),
        ],
      ),
    );
  }
}
