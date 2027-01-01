"""Negative controls for the exploratory harness. No Swift invocation."""
import unittest
from dataclasses import replace

from probes import ALL, IDS, SUITE, digest, m, project, raw_sources, samples
from isolated import evidence, selection
from cache_probe import key


class BenchmarkTests(unittest.TestCase):
    def test_coverage_can_only_drop_known_unchanged_cases(self):
        cases = samples()
        item = cases[0]
        data = project(raw_sources(cases))
        file = item.file.split("/")[-1]
        rows = {t:dict(coverage={file:[item.line] if t==ALL[0] else []},digest=digest(data)) for t in ALL}
        self.assertEqual(selection(rows,item,data), ALL[:1])
        for changed in ({item.file,"other.swift"},set(),{"unknown"}):
            self.assertEqual(selection(rows,item,data,changed), ALL)
        self.assertEqual(selection(rows,replace(item,line=0),data), ALL)
        self.assertEqual(selection(rows,item,{**data,"new":"modified"}), ALL)
        del rows[ALL[2]]
        self.assertEqual(selection(rows,item,data), ALL)

    def test_signal_missing_case_or_wrong_mutant_is_not_a_hit(self):
        suite,case = ALL[0].split("/")
        selector = "-["+SUITE+"."+suite+" "+case+"]"
        name = "Test Case '"+selector+"' "
        text = (name+"started.\nerror: "+selector+" : XCTAssertEqual failed\n"+name+"failed (0.1 seconds).\n"+
                "Test Suite 'selected' failed at 10:01\nPROBE_ACTIVE "+IDS[0]+"\n")
        build = dict(code=0,text="Build complete!")
        def probe(text, code=1, tests=ALL[:1], source=build):
            return evidence(source,dict(code=code,logSHA256=m.engine.digest(text.encode())),text,tests,IDS[0])
        self.assertEqual(probe(text)["status"],"detected")
        for wrong in (text.replace(IDS[0],IDS[1]),text+"PROBE_ACTIVE "+IDS[1]+"\n",
                      text.replace("XCTAssertEqual", "unhandled error"),text+"QA_TIMEOUT",text+"crashed"):
            with self.assertRaises(ValueError):
                probe(wrong)
        for override in (dict(code=124),dict(code=-9),dict(tests=ALL),dict(source=dict(code=1,text="Build failed"))):
            with self.assertRaises(ValueError):
                probe(text,**override)

    def test_cache_identity_includes_test_selection_and_implementation(self):
        p = samples()[0]
        ctx = {"source":"input","tools":"old","tests":ALL,"mode":"debug","judge":1}
        for k in ctx:
            self.assertNotEqual(key(ctx,p),key({**ctx,k:None},p))
        self.assertNotEqual(key(ctx,p),key(ctx,replace(p,test=ALL[2])))
        self.assertNotEqual(key(ctx,p),key(ctx,replace(p,after="false")))


if __name__ == "__main__":
    unittest.main()
