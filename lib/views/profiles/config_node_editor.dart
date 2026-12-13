import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:ubique/common/common.dart';
import 'package:ubique/features/form/form.dart';
import 'package:ubique/providers/action.dart';
import 'package:ubique/widgets/widgets.dart';

class ConfigNodeEditor extends StatefulWidget {
  const ConfigNodeEditor({super.key, required this.node});

  final ConfigNode node;

  @override
  State<ConfigNodeEditor> createState() => _ConfigNodeEditorState();
}

class _ConfigNodeEditorState extends State<ConfigNodeEditor> {
  late final Map<String, dynamic> _values = {...widget.node.definition};
  late final _name = TextEditingController(text: widget.node.name);
  late final _server = TextEditingController(
    text: '${_values['server'] ?? ''}',
  );
  late final _port = TextEditingController(text: '${_values['port'] ?? ''}');
  bool _invalid = false;

  @override
  void dispose() {
    _name.dispose();
    _server.dispose();
    _port.dispose();
    super.dispose();
  }

  void _save() {
    final port = int.tryParse(_port.text.trim());
    if (port == null ||
        port < 1 ||
        port > 65535 ||
        _server.text.trim().isEmpty ||
        _name.text.trim().isEmpty) {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop({
      ..._values,
      'name': _name.text.trim(),
      'server': _server.text.trim(),
      'port': port,
    });
  }

  Widget _text(String key, String title, {bool secret = false}) => FormRow(
    title: title,
    trailing: FormRowTextField(
      initialValue: _values[key]?.toString() ?? '',
      autocorrect: false,
      enableSuggestions: false,
      obscureText: secret,
      onChanged: (value) {
        if (value.isEmpty) {
          _values.remove(key);
        } else {
          _values[key] = value;
        }
        if (key == 'network') setState(() {});
      },
    ),
  );

  Widget _nestedText(String section, String key, String title) {
    final current = _values[section];
    final options = current is Map
        ? Map<String, dynamic>.from(current)
        : <String, dynamic>{};
    return FormRow(
      title: title,
      trailing: FormRowTextField(
        initialValue: options[key]?.toString() ?? '',
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (value) {
          final existing = _values[section];
          final next = existing is Map
              ? Map<String, dynamic>.from(existing)
              : <String, dynamic>{};
          if (value.isEmpty) {
            next.remove(key);
          } else {
            next[key] = value;
          }
          if (next.isEmpty) {
            _values.remove(section);
          } else {
            _values[section] = next;
          }
        },
      ),
    );
  }

  Widget _toggle(String key, String title) {
    final value = _values[key] == true;
    void update(bool next) => setState(() => _values[key] = next);
    return FormRow(
      title: title,
      onPressed: () => update(!value),
      trailing: Switch(value: value, onChanged: update),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final type = '${_values['type'] ?? ''}'.toLowerCase();
    final tlsTypes = {'vmess', 'vless', 'trojan', 'http', 'socks5'};
    return FormPage(
      title: '${l10n.edit} · $type',
      onSave: _save,
      error: _invalid ? l10n.importConfigInvalid : null,
      children: [
        generateGroup([
          FormRow(
            title: l10n.name,
            trailing: FormRowTextField(controller: _name),
          ),
          FormRow(
            title: l10n.server,
            trailing: FormRowTextField(
              controller: _server,
              autocorrect: false,
              enableSuggestions: false,
            ),
          ),
          FormRow(
            title: l10n.port,
            trailing: FormRowTextField(
              controller: _port,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            ),
          ),
          if ({'vmess', 'vless'}.contains(type))
            _text('uuid', 'UUID', secret: true),
          if ({
            'ss',
            'ssr',
            'trojan',
            'http',
            'socks5',
            'hysteria2',
            'tuic',
          }.contains(type))
            _text('password', l10n.password, secret: true),
          if (type == 'ss') _text('cipher', l10n.cipher),
        ]),
        const ListSectionGap(),
        generateGroup([
          if (tlsTypes.contains(type)) _toggle('tls', 'TLS'),
          if (tlsTypes.contains(type) ||
              {'hysteria2', 'tuic'}.contains(type)) ...[
            _text(
              type == 'trojan' || type == 'hysteria2' || type == 'tuic'
                  ? 'sni'
                  : 'servername',
              'SNI',
            ),
            _toggle('skip-cert-verify', l10n.skipCertVerify),
          ],
          if ({'vmess', 'vless', 'trojan'}.contains(type))
            _text('network', l10n.network),
          if (_values['network'] == 'ws')
            _nestedText('ws-opts', 'path', 'ws-opts.path'),
          if (_values['network'] == 'grpc')
            _nestedText(
              'grpc-opts',
              'grpc-service-name',
              'grpc-opts.grpc-service-name',
            ),
          _text('dialer-proxy', l10n.dialerProxy),
          _text('interface-name', l10n.interfaceName),
        ]),
      ],
    );
  }
}
