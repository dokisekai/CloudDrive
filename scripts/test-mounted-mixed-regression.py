#!/usr/bin/env python3
"""Fail-closed manifest and dry-run tests; never touches actual mounts."""
import copy, importlib.util, json, pathlib, subprocess, sys, tempfile, unittest, uuid
script=pathlib.Path(__file__).with_name('run-mounted-mixed-regression.py')
spec=importlib.util.spec_from_file_location('mixed',script);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
class MatrixGate(unittest.TestCase):
    def setUp(self):
        self.rows=[]
        for mode in m.M:
            for p in m.P:
                suffix=f'CD-Plain-{p}-123456' if mode=='plain' else f'CD-Live-{p}-MBP'
                self.rows.append({'mode':mode,'protocol':p,'mount':'CloudDrive-'+suffix,'domain_id':str(uuid.uuid4()),'physical_root':'/tmp/fixture/'+suffix})
    def test_all_twelve_required(self):
        self.assertEqual(len(m.validate(self.rows)),12)
        with self.assertRaises(ValueError):m.validate(self.rows[:-1])
    def test_duplicate_or_wrong_mount_rejected(self):
        for changes in ({'mount':'CloudDrive-personal'}, {'mode':'plain'}, {'domain_id':self.rows[1]['domain_id']}, {'physical_root':'/tmp/other'}):
            rows=copy.deepcopy(self.rows);rows[0].update(changes)
            with self.assertRaises(ValueError):m.validate(rows)
    def test_exactly_one_physical_source(self):
        rows=copy.deepcopy(self.rows);rows[0]['container']='test-server'
        with self.assertRaises(ValueError):m.validate(rows)
    def test_report_does_not_claim_missing_or_failed_cases(self):
        result={'mode':'plain','protocol':'FTP','operations':18,'passed':False,'phases':['scaffold','added','modified','copied']}
        report=m.coverage_markdown([result],'46')
        self.assertIn('18/432',report);self.assertIn('0/12',report)
        self.assertIn('| plain | FTP | 6/6 | 6/6 | 6/6 | — | — | — | 18/36 | FAIL |',report)
        self.assertIn('尚未完成',report)
        self.assertIn('前后确认：通过',m.coverage_markdown([result],'46',same_build=True))
    def test_dry_run_has_no_data_writes(self):
        with tempfile.TemporaryDirectory() as t:
            p=pathlib.Path(t);manifest=p/'fixture.json';manifest.write_text(json.dumps({'fixtures':self.rows}));out=p/'evidence'
            cmd=[sys.executable,str(script),'--manifest',str(manifest),'--evidence-dir',str(out)]
            denied=subprocess.run(cmd,capture_output=True,text=True);self.assertNotEqual(denied.returncode,0);self.assertFalse(out.exists())
            result=subprocess.run(cmd+['--dry-run'],capture_output=True,text=True,check=True)
            self.assertEqual(result.stdout.count('test-direct-mount-matrix.py'),6)
            self.assertEqual(result.stdout.count('run-finder-operation-matrix.py'),6)
            self.assertFalse(out.exists())
if __name__=='__main__':unittest.main()
