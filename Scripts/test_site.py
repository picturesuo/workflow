import struct
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path


class PreviewHead(HTMLParser):
    def __init__(self):
        super().__init__()
        self.tags = {}
        self.in_head = False

    def handle_starttag(self, tag, attrs):
        fields = dict(attrs)
        if tag == 'head':
            self.in_head = True
        elif self.in_head and tag == 'link' and fields.get('rel') == 'canonical':
            self.tags['canonical'] = fields.get('href')
        elif self.in_head and tag == 'meta':
            key = fields.get('property') or fields.get('name')
            self.tags[key] = fields.get('content')

    def handle_endtag(self, tag):
        if tag == 'head':
            self.in_head = False


class LaunchSiteTests(unittest.TestCase):
    def test_shared_links_and_crawler_discovery(self):
        """Both public links need a large preview and a discoverable canonical URL."""
        with tempfile.TemporaryDirectory() as temp:
            site = Path(temp) / 'public'
            subprocess.run([Path(__file__).with_name('build-site.sh'), site, 'true', 'false'],
                           check=True)
            root = 'https://workflow.picturesuo.com/'
            urls = [root, root + 'dictation-without-a-subscription.html']
            for url in urls:
                with self.subTest(url=url):
                    page = site / (url[len(root):] or 'index.html')
                    head = PreviewHead()
                    head.feed(page.read_text())
                    for key, expected in {
                        'canonical': url, 'og:url': url, 'twitter:card': 'summary_large_image',
                        'og:image': root + 'preview.png',
                        'og:image:width': '1200', 'og:image:height': '630',
                    }.items():
                        self.assertEqual(head.tags.get(key), expected, key)
                    for key in ('og:title', 'og:description', 'og:type', 'og:image:alt'):
                        self.assertTrue((head.tags.get(key) or '').strip(), key)

            with (site / 'preview.png').open('rb') as image:
                self.assertEqual(image.read(16), b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR')
                self.assertEqual(struct.unpack('>II', image.read(8)), (1200, 630))
            sitemap = ET.parse(site / 'sitemap.xml')
            ns = {'s': 'http://www.sitemaps.org/schemas/sitemap/0.9'}
            self.assertCountEqual([loc.text for loc in sitemap.findall('s:url/s:loc', ns)], urls)
            self.assertEqual((site / 'robots.txt').read_text().split(),
                             ['User-agent:', '*', 'Allow:', '/', 'Sitemap:', root + 'sitemap.xml'])


if __name__ == '__main__':
    unittest.main()
