#!/usr/bin/env python3
"""Rotation values, unset deletion, validation, and reload through the real driver."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
DRIVER = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / 'zig-out/bin/aqueous-backend-test').resolve()
MOUSE = 'input.mouse.rotation_angle'
TOUCHPAD = 'input.touchpad.rotation_angle'

with tempfile.TemporaryDirectory(prefix='aqueous-settings-rotation-') as tmp:
    base = Path(tmp)
    config = base / 'config/aqueous'
    config.mkdir(parents=True)
    for fixture in (ROOT / 'tests/fixtures').glob('*.toml'):
        (config / fixture.name).write_bytes(fixture.read_bytes())

    wm_path = config / 'wm.toml'
    layout_path = config / 'layout.toml'
    input_path = config / 'input.toml'
    wm_path.write_text(wm_path.read_text() + '''
# rotation base comment
[input.mouse]
rotation_angle = 10
rotation-angle = 20
accel_speed = 0.25 # keep base inline

[input.touchpad]
rotation_angle = 30
''')
    input_path.write_text(input_path.read_text() + '''
rotation-angle = 60 # sidecar touchpad angle
[input.mouse]
# rotation sidecar comment
rotation_angle = 40
rotation-angle = 50
natural_scroll = true # keep sidecar inline
''')
    layout_path.write_text(layout_path.read_text() + '''
# rotation layout comment
[input.mouse]
rotation_angle = 15
rotation-angle = 25
[input.touchpad]
rotation_angle = 35
natural_scroll = false # keep layout inline
''')

    bindir = base / 'bin'
    bindir.mkdir()
    fake = bindir / 'aqueousctl'
    fake.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
if sys.argv[1:] == ['session', 'reload', '--json']:
    with open(os.environ['RELOAD_LOG'], 'a') as log:
        log.write(json.dumps(pathlib.Path(os.environ['AQUEOUS_CONFIG']).read_text()) + '\\n')
    print(json.dumps(dict(ok=True, status='applied')))
    sys.exit(0)
print('[]')
''')
    fake.chmod(0o755)

    env = {k: v for k, v in os.environ.items()
           if not k.startswith('AQUEOUS_') and k not in ('WAYLAND_DISPLAY', 'DISPLAY', 'DBUS_SESSION_BUS_ADDRESS', 'LD_PRELOAD')}
    env.update(
        HOME=str(base), XDG_CONFIG_HOME=str(base / 'config'), XDG_STATE_HOME=str(base / 'state'),
        XDG_RUNTIME_DIR=str(base / 'runtime'), PATH=str(bindir) + ':' + env['PATH'],
        GSETTINGS_BACKEND='memory', AQUEOUS_CONFIG=str(wm_path), AQUEOUS_LAYOUT=str(config / 'layout.toml'),
        AQUEOUS_INPUT=str(input_path), AQUEOUS_OUTPUTS=str(config / 'outputs.toml'),
        AQUEOUS_RULES=str(config / 'rules.toml'), RELOAD_LOG=str(base / 'reload.log'),
    )

    def call(operation, request=None, ok=True):
        args = [str(DRIVER), operation, '--shell', 'none', '--report-reload', 'true']
        if request is not None:
            args += ['--request', '-']
        result = subprocess.run(args, input=json.dumps(request) if request is not None else None,
                                env=env, capture_output=True, text=True, timeout=15)
        response = json.loads(result.stdout)
        assert (result.returncode == 0) == ok, (result, response)
        assert response['ok'] == ok, response
        if operation == 'apply' and ok:
            assert 'reload=applied' in result.stderr, result.stderr
        return response

    def fields(response):
        return {field['id']: field for field in response['fields']}

    def without_rotation(source):
        return '\n'.join(
            line for line in source.splitlines()
            if line.split('=', 1)[0].strip() not in ('rotation_angle', 'rotation-angle')
        ) + '\n'

    def assert_device_default(response, field_id):
        field = fields(response)[field_id]
        assert field['value'] is None and field['default'] is None and field['raw'] is None, field
        assert field['configured'] is False and field['removable'] is True, field
        assert field['type'] == 'double' and field['min'] == 0 and field['max_exclusive'] == 360, field
        assert 'max' not in field, field

    snapshot = call('snapshot')
    assert snapshot['protocol'] == 1 and snapshot['helper_version'] == '1.5.4'
    projected = fields(snapshot)
    assert projected[MOUSE]['value'] == 50 and projected[MOUSE]['raw'] == '50'
    assert projected[MOUSE]['configured'] is True and projected[MOUSE]['inherited'] is False
    assert projected[TOUCHPAD]['value'] == 60 and projected[TOUCHPAD]['raw'] == '60'
    for field_id in (MOUSE, TOUCHPAD):
        field = projected[field_id]
        assert field['default'] is None and field['removable'] is True
        assert field['min'] == 0 and field['max_exclusive'] == 360 and 'max' not in field

    # With no input override, layout.toml wins over the wm.toml base values.
    layout_candidate = call('validate', {
        'protocol': 1, 'expected_generation': snapshot['generation'],
        'raw_files': {'input': without_rotation(input_path.read_text())},
    })
    projected = fields(layout_candidate)
    assert projected[MOUSE]['value'] == 25 and projected[MOUSE]['raw'] == '25'
    assert projected[TOUCHPAD]['value'] == 35 and projected[TOUCHPAD]['raw'] == '35'
    for field_id in (MOUSE, TOUCHPAD):
        assert projected[field_id]['inherited'] is True

    original_files = {path: path.read_bytes() for path in (wm_path, layout_path, input_path)}
    set_request = {
        'protocol': 1, 'expected_generation': snapshot['generation'],
        'changes': [
            {'id': MOUSE, 'operation': 'set', 'value': 90},
            {'id': TOUCHPAD, 'operation': 'set', 'value': 45.5},
        ],
    }
    validated = call('validate', set_request)
    assert validated['generation'] != snapshot['generation']
    assert original_files == {path: path.read_bytes() for path in original_files}
    applied = call('apply', set_request)
    projected = fields(applied)
    assert projected[MOUSE]['value'] == 90 and projected[MOUSE]['raw'] == '90'
    assert projected[TOUCHPAD]['value'] == 45.5 and projected[TOUCHPAD]['raw'] == '45.5'

    unset_request = {
        'protocol': 1, 'expected_generation': applied['generation'],
        'backup_dir': str(base / 'backups'), 'protected_apply': True,
        'changes': [{'id': MOUSE, 'operation': 'unset'}, {'id': TOUCHPAD, 'operation': 'unset'}],
    }
    unset_applied = call('apply', unset_request)
    assert unset_applied['generation'] != applied['generation']
    for field_id in (MOUSE, TOUCHPAD):
        assert_device_default(unset_applied, field_id)
    for path in (wm_path, layout_path, input_path):
        text = path.read_text()
        assert 'rotation_angle' not in text and 'rotation-angle' not in text, text
    assert '# rotation base comment' in wm_path.read_text()
    assert '# rotation layout comment' in layout_path.read_text()
    assert '# rotation sidecar comment' in input_path.read_text()
    assert 'accel_speed = 0.25 # keep base inline' in wm_path.read_text()
    assert 'natural_scroll = true # keep sidecar inline' in input_path.read_text()
    assert 'natural_scroll = false # keep layout inline' in layout_path.read_text()
    assert '# fixture comment must survive' in wm_path.read_text()
    backup = base / 'backups' / applied['generation']
    assert (backup / 'wm.toml').is_file() and (backup / 'layout.toml').is_file() and (backup / 'input.toml').is_file()

    # Repeating an absent unset does not rewrite either file or change generation.
    before_retry = {path: path.read_bytes() for path in (wm_path, layout_path, input_path)}
    retry = dict(unset_request, expected_generation=unset_applied['generation'])
    retried = call('apply', retry)
    assert retried['generation'] == unset_applied['generation']
    assert before_retry == {path: path.read_bytes() for path in before_retry}

    current_generation = retried['generation']
    for value in (-0.01, 360, 360.5, '90', True, None):
        request = {'protocol': 1, 'expected_generation': current_generation,
                   'changes': [{'id': MOUSE, 'value': value}]}
        response = call('validate', request, ok=False)
        assert response['code'] == 'invalid_value', response
    for change in (
        {'id': MOUSE, 'operation': 'unknown'},
        {'id': 'decoration.corner_radius', 'operation': 'unset'},
        {'id': MOUSE},
        {'id': MOUSE, 'operation': 'set'},
    ):
        response = call('validate', {'protocol': 1, 'expected_generation': current_generation, 'changes': [change]}, ok=False)
        assert response['code'] == 'invalid_value', response

    # Raw non-finite and wrong-type values are rejected before any write.
    valid_input = input_path.read_text()
    for raw in ('-1', '360', 'nan', 'inf', '-inf', '"90"', "'90'", 'true'):
        invalid_source = valid_input + '\n[input.mouse]\nrotation_angle = ' + raw + '\n'
        request = {'protocol': 1, 'expected_generation': current_generation, 'raw_files': {'input': invalid_source}}
        response = call('validate', request, ok=False)
        assert response['code'] == 'invalid_value', (raw, response)
        assert input_path.read_text() == valid_input

    reload_entries = [json.loads(line) for line in (base / 'reload.log').read_text().splitlines()]
    assert reload_entries[-1] == wm_path.read_text()

    # Invalid assignments are ignored during projection, just as by the
    # compositor. Layout remains effective when the input value is malformed.
    wm_path.write_text(without_rotation(wm_path.read_text()) + '''
[input.mouse]
rotation_angle = 70
rotation-angle = 360
[input.touchpad]
rotation_angle = nan
''')
    layout_path.write_text(without_rotation(layout_path.read_text()) + '''
[input.mouse]
rotation_angle = 80
rotation-angle = inf
[input.touchpad]
rotation_angle = 85
''')
    input_path.write_text(without_rotation(input_path.read_text()) + '''
[input.mouse]
rotation-angle = "bad"
[input.touchpad]
rotation_angle = 95
rotation-angle = 360
''')
    projected = fields(call('snapshot'))
    assert projected[MOUSE]['value'] == 80 and projected[MOUSE]['raw'] == '80'
    assert projected[MOUSE]['inherited'] is True
    assert projected[TOUCHPAD]['value'] == 95 and projected[TOUCHPAD]['raw'] == '95'
    assert projected[TOUCHPAD]['inherited'] is False

    # If no valid assignment remains, do not turn malformed raw values into
    # zero, NaN/infinity strings, or a fabricated configured rotation.
    wm_path.write_text(without_rotation(wm_path.read_text()) + '''
[input.mouse]
rotation_angle = nan
[input.touchpad]
rotation_angle = "bad"
''')
    layout_path.write_text(without_rotation(layout_path.read_text()) + '''
[input.mouse]
rotation-angle = inf
[input.touchpad]
rotation_angle = 360
''')
    input_path.write_text(without_rotation(input_path.read_text()) + '''
[input.mouse]
rotation_angle = true
[input.touchpad]
rotation-angle = -1
''')
    malformed = call('snapshot')
    for field_id in (MOUSE, TOUCHPAD):
        assert_device_default(malformed, field_id)

print('Rotation backend passed: snapshots, set/unset, duplicates, validation, backups, idempotence, layout precedence, and reload.')
