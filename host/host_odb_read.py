import hashlib
import json
import os
import re
import sys
import uuid
from odbAccess import openOdb

if len(sys.argv) not in (2, 3):
    raise ValueError('Expected odb_file and optional input_file basenames.')
odb_name = sys.argv[1]
inp_name = sys.argv[2] if len(sys.argv) == 3 else 'model.inp'
if not re.match(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,180}\.odb$', odb_name, re.IGNORECASE):
    raise ValueError('ODB argument must be a simple .odb filename, not a path.')
if not re.match(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,180}\.inp$', inp_name, re.IGNORECASE):
    raise ValueError('Input argument must be a simple .inp filename, not a path.')
work_dir = os.getcwd()
odb_path = os.path.join(work_dir, odb_name)
inp_path = os.path.join(work_dir, inp_name)
if not os.path.isfile(odb_path):
    raise IOError('ODB file does not exist in the selected working directory: ' + odb_name)
if not os.path.isfile(inp_path):
    raise IOError('Input file does not exist in the selected working directory: ' + inp_name)
with open(inp_path, 'rb') as source:
    inp_sha256 = hashlib.sha256(source.read()).hexdigest()
odb = openOdb(path=odb_path, readOnly=True)
try:
    step_names = list(odb.steps.keys())
    frame_count = sum(len(step.frames) for step in odb.steps.values())
    fields = []
    if step_names and odb.steps[step_names[-1]].frames:
        fields = sorted(odb.steps[step_names[-1]].frames[-1].fieldOutputs.keys())
    result = {
        'ok': True,
        'odb_file': odb_name,
        'odb_size_bytes': os.path.getsize(odb_path),
        'input_file': inp_name,
        'input_sha256': inp_sha256,
        'step_names': step_names,
        'step_count': len(step_names),
        'frame_count': frame_count,
        'last_frame_fields': fields,
    }
finally:
    odb.close()
summary_name = 'odb_summary_' + os.path.splitext(odb_name)[0] + '.json'
summary_path = os.path.join(work_dir, summary_name)
if os.path.exists(summary_path):
    raise IOError('Refusing to overwrite existing summary: ' + summary_name)
temp_path = summary_path + '.tmp-' + uuid.uuid4().hex
try:
    with open(temp_path, 'w') as target:
        json.dump(result, target, ensure_ascii=True, indent=2)
        target.write('\n')
    os.rename(temp_path, summary_path)
except Exception:
    try:
        if os.path.exists(temp_path):
            os.remove(temp_path)
    except Exception:
        pass
    raise
print('ODB_READ_OK steps=%d frames=%d fields=%s input_sha256=%s' % (
    result['step_count'], result['frame_count'], ','.join(result['last_frame_fields']), inp_sha256))
print('ODB_SUMMARY=' + summary_name)