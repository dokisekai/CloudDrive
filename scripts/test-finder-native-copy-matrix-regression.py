#!/usr/bin/env python3
"""Verifier unit tests: no actual File Provider or production I/O."""
import importlib.util, pathlib, shutil, tempfile, unittest
spec=importlib.util.spec_from_file_location("copy_matrix", pathlib.Path(__file__).with_name("test-finder-native-copy-matrix.py"))
m=importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
class CopyVerifierTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root=pathlib.Path(self.tmp.name)/"run"
        self.data=m.manifest("CloudDrive-CD-Live-WebDAV-MBP","CD-native-copy-test")
        m.prepare(self.root,self.data,self.root.parent/"manifest.json")
        self.ids={rel: "id-"+str(i) for i,rel in enumerate(m.expected_paths(self.data,False))}
        self.row={"size":1,"sha256":"a"*64}
        self.before={"objects":{"d/old":self.row},"duplicateDirectoryPointers":[]}
        self.baseline=m.verify(self.root,self.data,inventory=self.before,evaluate=self.evaluate)
        self.assertTrue(self.baseline["passed"])
    def evaluate(self,path):
        return {"confirmed":True,"itemIdentifier":self.ids[str(path.relative_to(self.root))]}
    def copy(self):
        for group in m.GROUPS:
            for source in (self.root/group/m.SRC).iterdir():
                target=self.root/group/m.DEST/source.name
                shutil.copytree(source,target) if source.is_dir() else shutil.copy2(source,target)
        for rel in list(self.data["files"])+self.data["directories"]:
            self.ids[m.destination(rel)]="new-"+self.ids[rel]
        additions={}
        for i in range(len(self.data["directories"])):
            additions[f"d/dir{i}/dir.c9r"]=self.row
            additions[f"d/backup{i}/dirid.c9r"]=self.row
        for i in range(len(self.data["files"])):
            additions[f"d/file{i}.c9r"]=self.row
        additions["d/long.c9s/name.c9s"]=self.row
        return {"objects":{**self.before["objects"],**additions},"duplicateDirectoryPointers":[]}
    def verify(self,inventory):
        return m.verify(self.root,self.data,baseline=self.baseline,inventory=inventory,evaluate=self.evaluate)
    def test_complete_six_groups(self):
        self.assertEqual(len(m.GROUPS),6)
        self.assertTrue(self.verify(self.copy())["passed"])
    def test_copy_missing_empty_directory(self):
        inventory=self.copy()
        (self.root/"02-single-folder"/m.DEST/"folder/empty").rmdir()
        self.assertFalse(self.verify(inventory)["passed"])
    def test_reused_identity(self):
        inventory=self.copy()
        source=next(iter(self.data["files"]))
        self.ids[m.destination(source)]=self.ids[source]
        self.assertFalse(self.verify(inventory)["passed"])
    def test_modified_original_ciphertext(self):
        inventory=self.copy()
        inventory["objects"]["d/old"]={"size":2,"sha256":"b"*64}
        self.assertFalse(self.verify(inventory)["passed"])
    def test_duplicate_directory_pointer(self):
        inventory=self.copy()
        inventory["duplicateDirectoryPointers"]=[["d/a/dir.c9r","d/b/dir.c9r"]]
        self.assertFalse(self.verify(inventory)["passed"])
    def test_wrong_copy_bytes(self):
        inventory=self.copy()
        dst=self.root/m.destination(next(iter(self.data["files"])))
        dst.write_bytes(b"x"*dst.stat().st_size)
        self.assertFalse(self.verify(inventory)["passed"])
    def test_remote_not_verified_fails(self):
        self.copy()
        self.assertFalse(self.verify(None)["passed"])
if __name__=="__main__": unittest.main()
