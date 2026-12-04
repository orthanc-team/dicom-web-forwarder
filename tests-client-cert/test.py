import logging
import pathlib
import subprocess
import unittest

import requests
from orthanc_api_client import OrthancApiClient
from orthanc_api_client import helpers
from orthanc_tools import OrthancTestDbPopulator

import generate_certs

here = pathlib.Path(__file__).parent.resolve()
certs = here / "certs"

logger = logging.getLogger('dicom-web-forwarder')
logger.setLevel(logging.DEBUG)

DESTINATION = "https://localhost:10043"


class DestinationClient:
    """Minimal client for the destination Orthanc (which requires a client certificate)."""

    def __init__(self, cert=None):
        self.cert = cert

    def get(self, path):
        return requests.get(DESTINATION + path, cert=self.cert, verify=str(certs / "ca.crt"), timeout=10)

    def study_ids(self):
        return self.get("/studies").json()

    def delete_all_content(self):
        for study_id in self.study_ids():
            requests.delete(f"{DESTINATION}/studies/{study_id}", cert=self.cert,
                            verify=str(certs / "ca.crt"), timeout=10)

    def wait_started(self, timeout=60):
        try:
            helpers.wait_until(self._is_up, timeout=timeout)
        except Exception as e:
            # don't hide why the destination is unreachable (TLS error, connection refused...)
            raise RuntimeError(f"destination Orthanc not reachable with client certificate "
                               f"(check `docker compose logs orthanc-destination`). Last error: {self._last_error!r}") from e

    _last_error = None

    def _is_up(self):
        try:
            return self.get("/system").status_code == 200
        except requests.RequestException as e:
            self._last_error = e
            return False


class TestForwarderClientCertificate(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        generate_certs.generate(certs, key_password="test-password")

        subprocess.run(["docker", "compose", "down", "-v"], cwd=here)
        subprocess.run(["docker", "compose", "up", "-d", "--build"], cwd=here, check=True)

        cls.valid_cert = (str(certs / "client.crt"), str(certs / "client.key"))
        cls.dest = DestinationClient(cert=cls.valid_cert)
        cls.dest.wait_started()

        cls.oa = OrthancApiClient('http://localhost:10042')
        cls.oa.wait_started()
        cls.oa_encrypted = OrthancApiClient('http://localhost:10044')
        cls.oa_encrypted.wait_started()

    @classmethod
    def tearDownClass(cls):
        subprocess.run(["docker", "compose", "down", "-v"], cwd=here)

    def setUp(self):
        self.oa.delete_all_content()
        self.oa_encrypted.delete_all_content()
        self.dest.delete_all_content()

    # --- sanity checks of the test setup: the destination really enforces mutual TLS

    def test_destination_rejects_requests_without_client_certificate(self):
        with self.assertRaises(requests.exceptions.SSLError):
            requests.get(DESTINATION + "/studies", verify=str(certs / "ca.crt"), timeout=10)

    def test_destination_rejects_certificate_from_unknown_ca(self):
        with self.assertRaises(requests.exceptions.RequestException):
            requests.get(DESTINATION + "/studies", verify=str(certs / "ca.crt"), timeout=10,
                         cert=(str(certs / "rogue-client.crt"), str(certs / "rogue-client.key")))

    def test_destination_accepts_valid_client_certificate(self):
        self.assertEqual(self.dest.get("/system").status_code, 200)

    # --- the forwarder itself

    def _forward_and_check(self, source):
        populator = OrthancTestDbPopulator(api_client=source, studies_count=5, random_seed=42,
                                           series_count=1, instances_count=1)
        populator.execute()

        # forwarded to the destination through mutual TLS, then deleted from the source
        helpers.wait_until(lambda: len(source.studies.get_all_ids()) == 0, timeout=30)
        self.assertEqual(len(self.dest.study_ids()), 5)

    def test_instances_are_forwarded_with_client_certificate(self):
        self._forward_and_check(self.oa)

    def test_instances_are_forwarded_with_password_protected_key(self):
        self._forward_and_check(self.oa_encrypted)

    def test_label_is_ignored_with_client_certificate(self):
        # DESTINATION_LABEL is set on the forwarder but can't be applied with a client certificate:
        # forwarding and deletion must work anyway and no label must have been created.
        self._forward_and_check(self.oa)
        labels = requests.get(DESTINATION + "/tools/labels", cert=self.valid_cert,
                              verify=str(certs / "ca.crt"), timeout=10).json()
        self.assertEqual(labels, [])


if __name__ == '__main__':
    logging.basicConfig(level=logging.DEBUG, format='%(asctime)s - %(name)s - %(levelname)s - %(message)s')
    unittest.main()
