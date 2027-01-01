"""Negative controls for the exploratory harness. No Swift invocation."""
import unittest
from dataclasses import replace
from pathlib import Path
from tempfile import TemporaryDirectory

from probes import ALL, IDS, SUITE, digest, m, project, raw_sources, samples
from isolated import evidence, selection
from cache_probe import key
from relocate import compare, verified_sources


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
        for damaged in (None, {}, {"coverage": {}}, dict(coverage={file:None},digest=digest(data)),
                        dict(coverage={file:[False]},digest=digest(data)),
                        dict(coverage={file:[item.line, "unknown"]},digest=digest(data))):
            self.assertEqual(selection({**rows, ALL[2]:damaged}, item, data), ALL)
        self.assertEqual(selection(rows, replace(item,file="elsewhere/"+file), data), ALL)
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

    def test_relocation_requires_exact_input_and_rejects_outside_sources(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            path = root/"Test.swift"
            path.write_bytes(b"class Test {}")
            checksum = m.engine.digest(path.read_bytes())
            self.assertEqual(verified_sources(root,{path.name:checksum}), {path.name:path.read_text()})
            link = root/"Alias.swift"
            link.symlink_to(path)
            for wrong in ({}, {path.name:"outdated"}, {str(path):checksum}, {"../Test.swift":checksum},
                          {link.name:checksum}, {"Test.swift/../Test.swift":checksum}):
                with self.assertRaises(ValueError):
                    verified_sources(root,wrong)

    def test_new_selectors_and_duplicate_discoveries_have_no_inherited_verdict(self):
        p = samples()[0]
        data = raw_sources([p])
        class Site:
            def capture(self, items, old):
                yield dict(item=items[0])

            def apply(self, recipes, current):
                item = recipes[0]["item"]
                yield item, m.engine.digest(item.apply(current[item.file]).encode())

        rows = list(compare(Site(),[p,replace(p,id="extra")],data,data,[replace(p,test="new")]))
        self.assertEqual([r["status"] for r in rows], ["new tests","duplicate"])
        self.assertEqual(rows[0]["test"], "new")
        self.assertEqual(rows[1]["first"],p.id)
        self.assertEqual(list(compare(Site(),[p],data,{},[]))[0]["status"],"review")
        self.assertEqual(list(compare(Site(),[p],data,data,[]))[0]["status"],"review")

    def test_cache_identity_includes_test_selection_and_implementation(self):
        p = samples()[0]
        ctx = {"source":"input","tools":"old","tests":ALL,"mode":"debug","judge":1}
        for k in ctx:
            self.assertNotEqual(key(ctx,p),key({**ctx,k:None},p))
        self.assertNotEqual(key(ctx,p),key(ctx,replace(p,test=ALL[2])))
        self.assertNotEqual(key(ctx,p),key(ctx,replace(p,after="false")))


if __name__ == "__main__":
    unittest.main()
