"""Keep the collapsed inventory tied to source schemas, not a manual field copy."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]


class InventoryTests(unittest.TestCase):
    def setUp(self):
        self.readme = (ROOT/'README.md').read_text()
        self.details = self.readme.split('<details>', 1)[1].split('</details>', 1)[0]

    def assert_documented(self, names):
        missing = sorted(name for name in names if f'`{name}`' not in self.details)
        self.assertEqual(missing, [], 'Source fields missing from collapsed inventory')

    def test_wispr_allowlist_is_complete(self):
        source = (ROOT/'Sources/DyadCore/WisprArchive.swift').read_text()
        allowlist = re.search(r'private static let fields = \[(.*?)\]', source, re.S).group(1)
        self.assert_documented(re.findall(r'"(\w+)"', allowlist))

    def test_schema_columns_and_window_context_are_complete(self):
        source = (ROOT/'Sources/DyadCore/Database.swift').read_text()
        columns = set()
        for body in re.findall(r'CREATE TABLE IF NOT EXISTS \w+\((.*?)\);', source, re.S):
            columns.update(re.findall(r'(?:^|,)\s*(\w+)\s+(?:INTEGER|TEXT|BLOB|REAL)', body))
        self.assertGreater(len(columns), 35)
        self.assert_documented(columns)
        record = (ROOT/'Sources/DyadCore/Record.swift').read_text()
        context = record.split('public struct WindowContext', 1)[1].split('public struct ContextFilter', 1)[0]
        self.assert_documented(re.findall(r'public var (\w+):', context))

    def test_supported_browser_bundle_ids_are_complete(self):
        source = (ROOT/'Sources/DyadCore/CollectionPolicy.swift').read_text()
        browsers = source.split('public enum BrowserSupport', 1)[1].split('public enum MetadataPolicy', 1)[0]
        self.assert_documented(re.findall(r'"([\w.]+)"', browsers))

    def test_details_are_collapsed_and_source_links_exist(self):
        self.assertEqual(self.readme.count('<details>'), 1)
        self.assertEqual(self.readme.count('</details>'), 1)
        self.assertNotIn('<details open', self.readme)
        self.assertIn('<summary>', self.details)
        for target in re.findall(r'\]\((Sources/[^)]+|viewer/[^)]+)\)', self.details):
            self.assertTrue((ROOT/target).is_file(), target)


if __name__ == '__main__':
    unittest.main()
