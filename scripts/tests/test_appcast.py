import base64
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch
import tempfile
import xml.etree.ElementTree as ET

spec = importlib.util.spec_from_file_location('make_appcast', Path(__file__).parents[1] / 'make-appcast.py')
appcast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(appcast)

class AppcastTests(unittest.TestCase):
    notes = "## Änderungen\n\n- Robuste Statusprüfung & bestätigtes `poweroff`."
    signature = base64.b64encode(bytes(range(64))).decode()
    def test_feed_points_to_exact_release_and_signed_archive(self):
        data = appcast.make_feed('0.3.0', 'v0.3.0', self.signature, 12345, 'Wiwaltill/Mac-Power-Schedule', self.notes)
        item = ET.fromstring(data).find('channel/item')
        self.assertEqual(item.findtext(f'{{{appcast.NAMESPACE}}}version'), '0.3.0')
        self.assertEqual(item.findtext(f'{{{appcast.NAMESPACE}}}minimumSystemVersion'), '13.0.0')
        enclosure = item.find('enclosure')
        self.assertEqual(enclosure.get('url'), 'https://github.com/Wiwaltill/Mac-Power-Schedule/releases/download/v0.3.0/Mac-Power-Schedule.zip')
        self.assertEqual(enclosure.get('length'), '12345')
        self.assertEqual(enclosure.get(f'{{{appcast.NAMESPACE}}}edSignature'), self.signature)
    def test_rejects_mismatched_or_unsafe_release_metadata(self):
        for version, tag, repository in [
            ('0.3.0', 'v0.2.1', 'Wiwaltill/Mac-Power-Schedule'),
            ('0.3.0', 'v0.3.0', 'owner/repo?redirect=bad'),
            ('0.3.0;command', 'v0.3.0;command', 'owner/repo'),
        ]:
            with self.subTest(tag=tag, repository=repository), self.assertRaises(ValueError):
                appcast.make_feed(version, tag, self.signature, 123, repository, self.notes)
    def test_rejects_missing_signature_or_empty_archive(self):
        for signature, length in [('', 123), ('not-a-signature', 123), (self.signature, 0)]:
            with self.subTest(length=length), self.assertRaises(ValueError):
                appcast.make_feed('0.3.0', 'v0.3.0', signature, length, 'owner/repo', self.notes)
    def test_release_notes_are_embedded_as_markdown_without_xml_injection(self):
        notes = self.notes + '\n\n<test> & </description> Unicode: äöü'
        item = ET.fromstring(appcast.make_feed('0.3.6', 'v0.3.6', self.signature, 123, 'owner/repo', notes)).find('channel/item')
        description = item.find('description')
        self.assertEqual(description.text, notes)
        self.assertEqual(description.get(f'{{{appcast.NAMESPACE}}}format'), 'markdown')
        self.assertEqual(len(description), 0)
        self.assertEqual(item.findtext(f'{{{appcast.NAMESPACE}}}fullReleaseNotesLink'), 'https://github.com/owner/repo/releases/tag/v0.3.6')

    def test_release_notes_must_exist_for_exact_version_and_not_be_empty(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(appcast, 'ROOT', Path(directory)):
            notes_directory = Path(directory) / 'docs/releases'
            notes_directory.mkdir(parents=True)
            for version in ['0.3.6', '../bad']:
                with self.assertRaises(ValueError):
                    appcast.load_release_notes(version)
            notes_file = notes_directory / 'v0.3.6.md'
            notes_file.write_text('   \n', encoding='utf-8')
            with self.assertRaises(ValueError):
                appcast.load_release_notes('0.3.6')
            notes_file.write_text(self.notes, encoding='utf-8')
            self.assertEqual(appcast.load_release_notes('0.3.6'), self.notes)

    def test_feed_rejects_empty_notes(self):
        with self.assertRaises(ValueError):
            appcast.make_feed('0.3.6', 'v0.3.6', self.signature, 123, 'owner/repo', ' \n')

if __name__ == '__main__':
    unittest.main()
