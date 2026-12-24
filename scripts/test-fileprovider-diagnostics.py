#!/usr/bin/env python3
"""Synthetic parser tests; no access to user vaults."""
import importlib.util, pathlib, unittest
spec=importlib.util.spec_from_file_location("diag",pathlib.Path(__file__).with_name("diagnose-fileprovider-item.py"))
diag=importlib.util.module_from_spec(spec);spec.loader.exec_module(diag)
class FileProviderDiagnosticsTests(unittest.TestCase):
    def test_confirmed(self):
        self.assertTrue(diag.parse_evaluate("isUploaded = 1;\nisUploading = 0;\nhasUnresolvedConflicts = 0;")["confirmed"])
    def test_exclamation(self):
        result=diag.parse_evaluate('isUploaded = 0;\nisUploading = 1;\nuploadingError = "Error Domain=NSFileProviderErrorDomain Code=-2009";')
        self.assertFalse(result["confirmed"]);self.assertIn("-2009",result["uploadingError"])
    def test_excluded_not_uploaded(self):
        self.assertFalse(diag.parse_evaluate("isUploaded = 1;\nisUploading = 0;\nisExcludedFromSync = 0;\nDecorations:\ncom.clouddrive.decoration.excluded: \"已排除同步\"")["confirmed"])
        self.assertFalse(diag.parse_evaluate("isUploaded = 1;\nisUploading = 0;\nisExcludedFromSync = 1;")["confirmed"])
    def test_no_false_success(self):
        self.assertFalse(diag.parse_evaluate("Provider supports upload: yes")["confirmed"])
        self.assertFalse(diag.parse_evaluate("isUploaded = 1;\nisUploading = 0;\nhasUnresolvedConflicts = 1;")["confirmed"])
        self.assertFalse(diag.parse_evaluate('isUploaded = 1;\nisUploading = 0;\nuploadingError = "error";')["confirmed"])
if __name__=="__main__":unittest.main()
