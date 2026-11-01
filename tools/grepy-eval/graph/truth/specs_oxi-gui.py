# Hand classification for corpus oxi-gui (Rust). Every rg -w hit of each name was read; see build_truth.py.
LANG = 'rust'
OVERLAY = True   # mirror = HEAD f5d49ee0 + working-tree overlay (373 status entries)
OTHER = 'other same-name symbol'
_HEX = ['src/theme/catalog.rs:79', 'src/app/settings_ui/appearance_panel/message_typography.rs:140']
_BH = ['src/agent/mini/mod.rs:73', 'src/agent/maky/mod.rs:493']
_UM = ['src/agent/mini/mod.rs:282', 'src/agent/maky/mod.rs:421']
_ALIVE = ['src/terminal.rs:283', 'src/agent/mcp.rs:55', 'src/agent/mcp/http.rs:88', 'src/agent/mcp/stdio.rs:152']
CALLERS = [
  dict(id='oxi-gui/redact_json', symbol='redact_json', file='src/agent/activity_log.rs', line=214, category='free fn (private, recursive)'),
  dict(id='oxi-gui/parse_models_response', symbol='parse_models_response', file='src/agent/models.rs', line=147, category='free fn (private) + #[test] callers'),
  dict(id='oxi-gui/session_file_path', symbol='session_file_path', file='src/session_store/paths.rs', line=47, category='free fn re-exported (pub(crate) use) + path-qualified calls'),
  dict(id='oxi-gui/short_path', symbol='short_path', file='src/ui/messages/tool_format.rs', line=95, category='free fn (private)'),
  dict(id='oxi-gui/configured_session_dir', symbol='configured_session_dir', file='src/session_store/paths.rs', line=8, category='free fn, cross-module'),
  dict(id='oxi-gui/load_workspace_sessions', symbol='load_workspace_sessions', file='src/session_store.rs', line=59, category='free fn, crate:: path calls, tests'),
  dict(id='oxi-gui/wire_fingerprint_for', symbol='wire_fingerprint_for', file='src/agent/runner.rs', line=20, category='free fn + tests in child module file'),
  dict(id='oxi-gui/load_unified', symbol='load_unified', file='src/secrets.rs', line=235, category='free fn, crate::secrets:: calls'),
  dict(id='oxi-gui/OxiApp::ensure_active_session_loaded', symbol='ensure_active_session_loaded', qualified='OxiApp::ensure_active_session_loaded', file='src/app/mod.rs', line=934, kind='method', category='method (impl split across files)'),
  dict(id='oxi-gui/OxiApp::finish_assistant_stream', symbol='finish_assistant_stream', qualified='OxiApp::finish_assistant_stream', file='src/app/streaming.rs', line=921, kind='method', category='method (impl split across files)'),
  dict(id='oxi-gui/ApprovalGate::with_bash_allowlist', symbol='with_bash_allowlist', qualified='ApprovalGate::with_bash_allowlist', file='src/agent/approval.rs', line=328, kind='method', category='builder method in call chains'),
  dict(id='oxi-gui/catalog::parse_hex_color', symbol='parse_hex_color', qualified='theme::catalog::parse_hex_color', file='src/theme/catalog.rs', line=79, defs=_HEX,
       collision=True, collides_with=['src/app/settings_ui/appearance_panel/message_typography.rs:140'], category='same-name collision (pub fn)',
       except_={'src/app/settings_ui/appearance_panel/message_typography.rs:214': OTHER}),
  dict(id='oxi-gui/message_typography::parse_hex_color', symbol='parse_hex_color', qualified='message_typography::parse_hex_color', file='src/app/settings_ui/appearance_panel/message_typography.rs', line=140, defs=_HEX,
       collision=True, collides_with=['src/theme/catalog.rs:79'], category='same-name collision (private fn, 1 caller)',
       except_={f'src/theme/catalog.rs:{n}': OTHER for n in (98, 260, 261, 262, 263, 264, 265)}),
  dict(id='oxi-gui/mini::build_history', symbol='build_history', qualified='agent::mini::build_history', file='src/agent/mini/mod.rs', line=73, defs=_BH,
       collision=True, collides_with=['src/agent/maky/mod.rs:493'], category='same-name collision; one caller via super::super::',
       except_={f'src/agent/maky/mod.rs:{n}': OTHER for n in (3293, 3311, 3357, 3362, 3375)}),
  dict(id='oxi-gui/maky::build_history', symbol='build_history', qualified='agent::maky::build_history', file='src/agent/maky/mod.rs', line=493, defs=_BH,
       collision=True, collides_with=['src/agent/mini/mod.rs:73'], category='same-name collision (only test callers)',
       except_=dict({f'src/agent/mini/mod.rs:{n}': OTHER for n in (387, 698, 714, 721, 887, 924, 926, 959)}, **{'src/agent/mini/sol/runtime.rs:267': OTHER + ' (super::super:: = agent::mini)'})),
  dict(id='oxi-gui/mini::user_message', symbol='user_message', qualified='agent::mini::user_message', file='src/agent/mini/mod.rs', line=282, defs=_UM,
       collision=True, collides_with=['src/agent/maky/mod.rs:421'], category='same-name collision (private fns)',
       except_=dict({f'src/agent/maky/mod.rs:{n}': OTHER for n in (455, 507, 520)}, **{'src/agent/maky/conversation_copy_tests.rs:21': OTHER, 'src/agent/maky/local_attachments_tests.rs:15': OTHER})),
  dict(id='oxi-gui/maky::user_message', symbol='user_message', qualified='agent::maky::user_message', file='src/agent/maky/mod.rs', line=421, defs=_UM,
       collision=True, collides_with=['src/agent/mini/mod.rs:282'], category='same-name collision; crate::agent::maky:: and maky:: calls from test files',
       except_={f'src/agent/mini/mod.rs:{n}': OTHER for n in (78, 89, 652)}),
  dict(id='oxi-gui/TerminalSession::is_alive', symbol='is_alive', qualified='TerminalSession::is_alive', file='src/terminal.rs', line=283, kind='method', defs=_ALIVE,
       collision=True, collides_with=['src/agent/mcp.rs:55 (trait Transport::is_alive)'], category='method; name shared with a trait method',
       except_={'src/agent/mcp.rs:94': OTHER + ' (dyn Transport)', 'src/agent/mcp.rs:261': OTHER + ' (dyn Transport)', 'src/agent/mcp/stdio.rs:117': OTHER + ' (StdioTransport)'}),
  dict(id='oxi-gui/Transport::is_alive', symbol='is_alive', qualified='Transport::is_alive', file='src/agent/mcp.rs', line=55, kind='trait method', defs=_ALIVE,
       collision=True, collides_with=['src/terminal.rs:283 (TerminalSession::is_alive)'], category='trait method called through Arc<dyn Transport>',
       except_={'src/terminal.rs:291': OTHER + ' (TerminalSession)', 'src/app/terminal_panel.rs:50': OTHER + ' (TerminalSession)', 'src/app/terminal_panel.rs:153': OTHER + ' (TerminalSession)'},
       ignore={'src/agent/mcp/stdio.rs:117': 'self.is_alive() inside impl Transport for StdioTransport: static call of the impl; neither required nor penalized'}),
]
CALLEES = [
  dict(id='oxi-gui/callees/session_file_path', symbol='session_file_path', file='src/session_store/paths.rs', line=47,
       callees=[('src/session_store/paths.rs', 8, 'configured_session_dir'), ('src/session_store/paths.rs', 66, 'agent_dir'),
                ('src/session_store/paths.rs', 16, 'default_session_dir'), ('src/session_store/paths.rs', 56, 'generate_session_id')],
       excluded_calls=['PathBuf::from', 'Path::new', 'unwrap_or_else', 'dir.join', 'format!', 'as_deref (std)']),
  dict(id='oxi-gui/callees/load_workspace_sessions', symbol='load_workspace_sessions', file='src/session_store.rs', line=59,
       callees=[('src/session_store.rs', 64, 'load_workspace_sessions_from'), ('src/session_store/paths.rs', 66, 'agent_dir')],
       excluded_calls=['Path::new']),
  dict(id='oxi-gui/callees/OxiApp::finish_assistant_stream', symbol='finish_assistant_stream', qualified='OxiApp::finish_assistant_stream', file='src/app/streaming.rs', line=921, kind='method',
       callees=[('src/app/mod.rs', 468, 'OxiApp::session_mut_by_key'), ('src/trace.rs', 251, 'SessionTrace::finish'), ('src/trace.rs', 9, 'trace::now_ms'),
                ('src/model.rs', 292, 'ChatMessage::finish_streaming'), ('src/app/persistence.rs', 9, 'OxiApp::queue_session_save'),
                ('src/app/mod.rs', 363, 'OxiApp::run_state'), ('src/agent/events.rs', 63, 'TokenUsage::is_zero'), ('src/app/mod.rs', 367, 'OxiApp::run_state_mut'),
                ('src/app/state.rs', 438, 'SessionRunState::end_waiting_response'), ('src/app/state.rs', 376, 'SessionRunState::clear_interactions')],
       excluded_calls=['iter_mut/rev/find/map/filter (std)', 'field accesses']),
  dict(id='oxi-gui/callees/redact_json', symbol='redact_json', file='src/agent/activity_log.rs', line=214,
       callees=[('src/agent/activity_log.rs', 195, 'is_secret_key'), ('src/agent/activity_log.rs', 266, 'redact_text')],
       excluded_calls=['redact_json (self-recursion, ignored)', 'serde_json Value::as_str/get/is_null/is_number', 'chars/count/take/collect', 'format!']),
  dict(id='oxi-gui/callees/OxiApp::initial_workspace_sessions', symbol='initial_workspace_sessions', qualified='OxiApp::initial_workspace_sessions', file='src/app/mod.rs', line=633, kind='method',
       callees=[('src/app/mod.rs', 614, 'OxiApp::blank_session'), ('src/session_store.rs', 59, 'session_store::load_workspace_sessions')],
       excluded_calls=['vec!', 'is_empty']),
]
_IMPACT = ['oxi-gui/load_unified', 'oxi-gui/session_file_path', 'oxi-gui/configured_session_dir', 'oxi-gui/OxiApp::finish_assistant_stream', 'oxi-gui/Transport::is_alive']

def _mk():
    qs = []
    for q in CALLERS:
        q = dict(q); q['op'] = 'callers'
        if 'except_' in q: q['except'] = q.pop('except_')
        qs.append(q)
    for q in CALLEES:
        q = dict(q); q['op'] = 'callees'; qs.append(q)
    for q in [x for x in qs if x['id'] in _IMPACT]:
        q = dict(q); q['op'] = 'impact'; q['id'] = q['id'].replace('oxi-gui/', 'oxi-gui/impact/'); qs.append(q)
    for q in qs:
        if q['op'] == 'callers': q['id'] = q['id'].replace('oxi-gui/', 'oxi-gui/callers/')
    return qs
QUERIES = _mk()
