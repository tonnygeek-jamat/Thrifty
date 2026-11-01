# Hand classification for corpus thrifty (Zig, commit 3551cbd, clean). Every rg -w hit was read.
LANG = 'zig'
OVERLAY = False
OTHER = 'other same-name symbol'
BEC = ['src/miniswe/environments/singularity.zig:153', 'src/miniswe/environments/docker.zig:187']
HPI = ['src/miniswe/tui/terminal/cursor_probe.zig:107', 'src/miniswe/tui/terminal/theme_monitor.zig:72']
CALLERS = [
  dict(id='thrifty/codegraphStatusText', symbol='codegraphStatusText', file='src/miniswe/grepy.zig', line=347, category='private fn, same file'),
  dict(id='thrifty/procrun::runSession', symbol='runSession', qualified='procrun.runSession', file='src/miniswe/procrun.zig', line=145,
       category='pub fn called as procrun.runSession from 5 files (methods, free fns, a test)'),
  dict(id='thrifty/bashSearchViolation', symbol='bashSearchViolation', qualified='grepy.bashSearchViolation', file='src/miniswe/grepy.zig', line=625, no_auto_import=True,
       category='pub fn; one caller through the module alias grepy_mod, one test binds it to a local const (const v = grepy.bashSearchViolation) and calls v(...)'),
  dict(id='thrifty/singularity::buildExecCommand', symbol='buildExecCommand', qualified='singularity.buildExecCommand', file='src/miniswe/environments/singularity.zig', line=153, defs=BEC,
       collision=True, collides_with=[BEC[1]], category='same-name pub fns in sibling modules; tests call singularity.buildExecCommand',
       except_={'src/miniswe/environments/docker.zig:103': OTHER, 'tests/unit/docker_env_test.zig:145': OTHER}),
  dict(id='thrifty/docker::buildExecCommand', symbol='buildExecCommand', qualified='docker.buildExecCommand', file='src/miniswe/environments/docker.zig', line=187, defs=BEC,
       collision=True, collides_with=[BEC[0]], category='same-name pub fns in sibling modules',
       except_={'src/miniswe/environments/singularity.zig:81': OTHER, 'tests/unit/singularity_env_test.zig:137': OTHER,
                'tests/unit/singularity_env_test.zig:162': OTHER, 'tests/unit/singularity_env_test.zig:192': OTHER}),
  dict(id='thrifty/cursor_probe.Parser::hasPendingInput', symbol='hasPendingInput', qualified='cursor_probe.Parser.hasPendingInput', file='src/miniswe/tui/terminal/cursor_probe.zig', line=107, kind='method', defs=HPI,
       collision=True, collides_with=[HPI[1]], category='method; same-name method of another struct; one caller calls both (field-type dispatch)',
       except_={'src/miniswe/tui/terminal/theme_monitor.zig:80': OTHER, 'src/miniswe/tui/terminal/theme_monitor.zig:454': OTHER, 'src/miniswe/tui/terminal/theme_monitor.zig:460': OTHER,
                'src/miniswe/tui/terminal/theme_monitor.zig:465': OTHER, 'src/miniswe/tui/input/ui_runtime.zig:676': OTHER + ' (terminal_theme_monitor: theme_monitor.Monitor)'}),
  dict(id='thrifty/theme_monitor.Monitor::hasPendingInput', symbol='hasPendingInput', qualified='theme_monitor.Monitor.hasPendingInput', file='src/miniswe/tui/terminal/theme_monitor.zig', line=72, kind='method', defs=HPI,
       collision=True, collides_with=[HPI[0]], category='method; same-name method of another struct',
       except_={'src/miniswe/tui/terminal/cursor_probe.zig:582': OTHER, 'src/miniswe/tui/terminal/cursor_probe.zig:588': OTHER, 'src/miniswe/tui/terminal/cursor_probe.zig:617': OTHER,
                'src/miniswe/tui/terminal/cursor_probe.zig:624': OTHER, 'src/miniswe/tui/terminal/cursor_probe.zig:632': OTHER,
                'src/miniswe/tui/input/ui_runtime.zig:677': OTHER + ' (terminal_cursor_probe: cursor_probe.Parser)'}),
  dict(id='thrifty/exitMessage', symbol='exitMessage', qualified='exceptions.exitMessage', file='src/miniswe/exceptions.zig', line=61, category='pub fn, 4 wrappers in the same file'),
  dict(id='thrifty/ProviderModel::ignoresCostErrors', symbol='ignoresCostErrors', qualified='ProviderModel.ignoresCostErrors', file='src/miniswe/models/providers.zig', line=263, kind='method',
       category='private method, self.-calls (4 sites, 1 caller)'),
  dict(id='thrifty/ThriftyApp::grepyLabelOf', symbol='grepyLabelOf', qualified='ThriftyApp.grepyLabelOf', file='src/miniswe/tui/app.zig', line=4002, kind='method', category='method in a 7k-line file'),
  dict(id='thrifty/ThriftyApp::shouldAutoCompact', symbol='shouldAutoCompact', qualified='ThriftyApp.shouldAutoCompact', file='src/miniswe/tui/app.zig', line=6638, kind='method',
       category='pub method; integration-test callers in another directory'),
  # added 2026-10-31 (run 3): every rg -w hit read (comment / test-name strings excluded by the builder rules)
  dict(id='thrifty/terminateLiveGroups', symbol='terminateLiveGroups', qualified='procrun.terminateLiveGroups', file='src/miniswe/procrun.zig', line=110,
       category='pub fn called through module paths (procrun., miniswe.procrun.) from the TUI exit guard and a test; comment + test-name mentions'),
  dict(id='thrifty/loadInstances', symbol='loadInstances', qualified='dataset.loadInstances', file='src/miniswe/dataset.zig', line=61,
       category='pub fn via a local module alias (dataset_mod), the full path (miniswe.dataset.) and a test; a longer same-prefix name (loadInstancesFrom) nearby'),
  dict(id='thrifty/apiModelName', symbol='apiModelName', qualified='litellm.apiModelName', file='src/miniswe/models/litellm.zig', line=374,
       category='pub fn; its 4 callers are all methods named query (3 files, 2 of them in the same file)'),
  dict(id='thrifty/processEnvMap', symbol='processEnvMap', qualified='cli.processEnvMap', file='src/miniswe/run/cli.zig', line=7,
       category='pub fn called as cli.processEnvMap from 4 binaries; every caller is a fn named run'),
  dict(id='thrifty/ThriftyApp::estimatedContextTokens', symbol='estimatedContextTokens', qualified='ThriftyApp.estimatedContextTokens', file='src/miniswe/tui/app.zig', line=6586, kind='method',
       category='pub method; self.-calls in 3 methods + an integration-test caller'),
]
CALLEES = [
  dict(id='thrifty/callees/codegraphStatusText', symbol='codegraphStatusText', file='src/miniswe/grepy.zig', line=347,
       callees=[('src/miniswe/procrun.zig', 145, 'procrun.runSession')], excluded_calls=[]),
  dict(id='thrifty/callees/collectFacts', symbol='collectFacts', file='src/miniswe/grepy.zig', line=353,
       callees=[('src/miniswe/grepy.zig', 319, 'shellEnv'), ('src/miniswe/fsutil.zig', 40, 'fsutil.getCwd'), ('src/miniswe/grepy.zig', 341, 'whichShell'),
                ('src/miniswe/grepy.zig', 470, 'findGrepyRoot'), ('src/miniswe/grepy.zig', 347, 'codegraphStatusText'), ('src/miniswe/grepy.zig', 245, 'parseCodegraphStatus'),
                ('src/miniswe/grepy.zig', 272, 'parseFileCount'), ('src/miniswe/grepy.zig', 277, 'parseNodeCount'), ('src/miniswe/fsutil.zig', 4, 'fsutil.fileExists')],
       excluded_calls=['std.fmt.allocPrint']),
  dict(id='thrifty/callees/exec', symbol='exec', qualified='grepy.exec', file='src/miniswe/grepy.zig', line=392,
       callees=[('src/miniswe/procrun.zig', 145, 'procrun.runSession')], excluded_calls=[]),
  dict(id='thrifty/callees/ProviderModel::calculateCost', symbol='calculateCost', qualified='ProviderModel.calculateCost', file='src/miniswe/models/providers.zig', line=370, kind='method',
       callees=[('src/miniswe/models/litellm.zig', 565, 'litellm.floatOf'), ('src/miniswe/models/providers.zig', 263, 'ProviderModel.ignoresCostErrors'),
                ('src/miniswe/models/error_text.zig', 36, 'Slot.print'), ('src/miniswe/models/usage_tokens.zig', 75, 'usage_tokens.normalize'),
                ('src/miniswe/models/litellm.zig', 576, 'litellm.intOf'), ('src/miniswe/models/litellm.zig', 538, 'litellm.registeredCostFor'),
                ('src/miniswe/models/litellm.zig', 520, 'litellm.tokenCost')],
       excluded_calls=['std.mem.eql', 'response.object.get', 'builtins (@constCast, @intCast, @max)']),
  dict(id='thrifty/callees/Runtime::hasPendingTerminalInput', symbol='hasPendingTerminalInput', qualified='Runtime.hasPendingTerminalInput', file='src/miniswe/tui/input/ui_runtime.zig', line=674, kind='method',
       callees=[('src/miniswe/tui/input/ui_runtime.zig', 670, 'Runtime.hasPendingTerminalAction'), ('src/miniswe/tui/terminal/theme_monitor.zig', 72, 'Monitor.hasPendingInput'),
                ('src/miniswe/tui/terminal/cursor_probe.zig', 107, 'Parser.hasPendingInput')],
       excluded_calls=[]),
]
_IMPACT = ['thrifty/procrun::runSession', 'thrifty/codegraphStatusText', 'thrifty/exitMessage', 'thrifty/cursor_probe.Parser::hasPendingInput', 'thrifty/ThriftyApp::grepyLabelOf']

def _mk():
    qs = []
    for q in CALLERS:
        q = dict(q); q['op'] = 'callers'
        if 'except_' in q: q['except'] = q.pop('except_')
        qs.append(q)
    for q in CALLEES:
        q = dict(q); q['op'] = 'callees'; qs.append(q)
    for q in [x for x in qs if x['id'] in _IMPACT]:
        q = dict(q); q['op'] = 'impact'; q['id'] = q['id'].replace('thrifty/', 'thrifty/impact/'); qs.append(q)
    for q in qs:
        if q['op'] == 'callers': q['id'] = q['id'].replace('thrifty/', 'thrifty/callers/')
    return qs
QUERIES = _mk()
