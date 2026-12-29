import unittest
from argparse import Namespace
from unittest.mock import Mock, patch

import acceptance as probe


class Checks(unittest.TestCase):
    def test_origin(self):
        for origin in ("http://example.org", "https://x.invalid/api", "https://u:p@example.org",
                       "https://x.invalid?key=bad", "https://example.org:0", "https://example.org\\"):
            with self.subTest(origin=origin), self.assertRaises(probe.CheckError):
                probe.connection(origin)

    def test_events(self):
        self.assertEqual(list(probe.events(
            b': ping\r\n\r\nevent: item\r\ndata: {"x":\r\ndata: 2}\r\n\r\ndata: [DONE]\n\n'
        )), [{"x": 2}, "[DONE]"])
        for event in (b'data: {"error":"internal"}\n\n', b'data: {}\n', b'data: [DONE]'):
            with self.assertRaises(probe.CheckError):
                list(probe.events(event))

    def test_chat_requires_text_usage_and_a_terminal_frame(self):
        text = {"choices": [{"delta": {"content": "OK"}}]}
        usage = {"usage": {"total_tokens": 8}}
        frames = [text, usage, "[DONE]"]
        self.assertEqual(probe.chat(lambda *a, **k: frames, "test"), 8)
        for index in range(3):
            with self.assertRaises(probe.CheckError):
                probe.chat(lambda *a, **k: frames[:index] + frames[index + 1:], "test")

    def test_responses_requires_stateless_completion(self):
        for data in ([{"type": "response.failed"}], [{"type": "response.completed",
                      "response": {"status": "completed", "store": True}}]):
            with self.assertRaises(probe.CheckError):
                probe.responses(lambda *a, **k: data, "test", True)

    def test_lookups_are_opt_in_and_check_expected_answers(self):
        call = Mock(side_effect=[{"type": "A", "data": ["192.0.2.6", "192.0.2.7"]},
                                 {"data": {"country": {"iso_code": "XX"}}}])
        probe.lookups(call, [], None, None)
        call.assert_not_called()
        probe.lookups(call, ["dns", "ip_location"], ("example.org", "192.0.2.7"),
                      ("192.0.2.7", "xx"))
        self.assertEqual(call.call_count, 2)
        call.assert_called_with("/lookup/ip", body={"query": "192.0.2.7"})

    def test_empty_or_wrong_results_fail_before_inference(self):
        for data in ([], ["192.0.2.9"], "192.0.2.7"):
            with self.assertRaises(probe.CheckError):
                probe.lookups(Mock(return_value={"type": "A", "data": data}), ["dns"],
                              ("example.org", "192.0.2.7"), None)
        for data in (None, {}, {"country": {"iso_code": "ZZ"}}):
            with self.assertRaises(probe.CheckError):
                probe.lookups(Mock(return_value={"data": data}), ["ip_location"],
                              None, ("192.0.2.7", "XX"))

    @patch("acceptance.time.sleep")
    def test_eventual_usage(self, sleep):
        before = {"total_requests": 1, "total_tokens": 1}
        fresh = {"total_requests": 2, "total_tokens": 6}
        values = iter([before, fresh])
        probe.usage_changed(lambda _: next(values), before, 1, 5)
        self.assertEqual(sleep.call_count, 2)
        with self.assertRaises(probe.CheckError):
            probe.usage_changed(lambda _: fresh, before, 2, 5)

    @patch.dict("os.environ", GSMLG_BACKEND_TEST_EMAIL="test@example.org",
                GSMLG_BACKEND_TEST_PASSWORD="test-only")
    @patch("acceptance.request")
    def test_failure_still_logs_out(self, request):
        login = {"account_id": "a", "device_id": "d", "access_token": "old", "refresh_token": "r"}
        request.side_effect = [
            None, None, None, {"api_version": 1}, None, login,
            dict(login, access_token="new", refresh_token="r2"),
            None, {"id": "other"}, None,
        ]
        with self.assertRaises(probe.CheckError):
            probe.run(Namespace(origin="https://test.invalid", model="test"))
        self.assertTrue(request.call_args.args[1].endswith("/auth/logout"))
        self.assertEqual(request.call_args.kwargs["token"], "new")
