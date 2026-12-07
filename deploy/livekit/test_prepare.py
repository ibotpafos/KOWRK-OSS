import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class PrepareTest(unittest.TestCase):
    def test_private_config_and_refuse_overwrite(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            api = base / "api-secret"
            turn = base / "turn-secret"
            api.write_text("a" * 32)
            turn.write_text("b" * 32)
            turn.chmod(0o600)
            output = base / "rendered"
            command = [sys.executable, str(Path(__file__).with_name("prepare.py")),
                       "--output", str(output), "--public-ip", "8.8.8.8",
                       "--turn-host", "turn.example.com", "--api-key", "testkey",
                       "--api-secret-file", str(api), "--turn-secret-file", str(turn)]
            first = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(first.returncode, 0, first.stderr)
            self.assertEqual(json.loads((output / "keys.yaml").read_text()), {"testkey": "a" * 32})
            self.assertEqual((output / "keys.yaml").stat().st_mode & 0o777, 0o600)
            config = (output / "livekit.yaml").read_text()
            self.assertIn('node_ip: "8.8.8.8"', config)
            self.assertIn('host: "turn.example.com"', config)
            self.assertIn("secret_file: /run/secrets/turn_secret", config)
            self.assertNotIn("a" * 32, config + first.stdout)
            second = subprocess.run(command, capture_output=True, text=True)
            self.assertNotEqual(second.returncode, 0)
            self.assertEqual((output / "livekit.yaml").read_text(), config)
            command[command.index("8.8.8.8")] = "127.0.0.1"
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)


if __name__ == "__main__":
    unittest.main()
