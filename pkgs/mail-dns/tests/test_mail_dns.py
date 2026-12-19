import unittest

from mail_dns import SpfError, plan, spf_lookups, spf_passes, txt_content, txt_value


def record(id, type, name, content, priority=None):
    return {"id": id, "type": type, "name": name, "content": content, "priority": priority}


def want(type, name, match, content, priority=None):
    return {"type": type, "name": name, "match": match, "content": content, "priority": priority}


SPF = want("TXT", "example.com", "v=spf1", "v=spf1 mx -all")


class PlanTest(unittest.TestCase):
    def test_changes_only_the_record_it_owns(self):
        # DNSControl turned the verification record into the SPF here.
        verification = record("1", "TXT", "example.com", '"google-site-verification=abc"')
        old = record("2", "TXT", "example.com", '"v=spf1 +a +mx ~all"')
        self.assertEqual(plan([SPF], [verification, old]), [("update", old, SPF)])

    def test_creates_a_missing_record_beside_others(self):
        verification = record("1", "TXT", "example.com", '"google-site-verification=abc"')
        self.assertEqual(plan([SPF], [verification]), [("create", SPF)])

    def test_up_to_date_records_need_nothing(self):
        current = record("2", "TXT", "example.com", '"v=spf1 mx -all"')
        self.assertEqual(plan([SPF], [current]), [])

    def test_deletes_a_second_owned_record(self):
        current = record("2", "TXT", "example.com", '"v=spf1 mx -all"')
        extra = record("3", "TXT", "example.com", '"v=spf1 include:old.example ~all"')
        self.assertEqual(plan([SPF], [extra, current]), [("delete", extra)])

    def test_leaves_other_names_and_types_alone(self):
        other_name = record("1", "TXT", "envelope.example.com", '"v=spf1 include:amazonses.com ~all"')
        other_type = record("2", "MX", "envelope.example.com", "feedback-smtp.example", 10)
        self.assertEqual(plan([SPF], [other_name, other_type]), [("create", SPF)])

    def test_mx_priority_counts(self):
        mx = want("MX", "example.com", "", "mail.example.org", 10)
        current = record("1", "MX", "example.com", "mail.example.org", 20)
        self.assertEqual(plan([mx], [current]), [("update", current, mx)])

    def test_chunked_txt_matches_the_joined_value(self):
        key = "v=DKIM1; k=rsa; p=" + "A" * 400
        dkim = want("TXT", "mail._domainkey.example.com", "", key)
        current = record("1", "TXT", "mail._domainkey.example.com", txt_content(key))
        self.assertEqual(plan([dkim], [current]), [])


class TxtTest(unittest.TestCase):
    def test_round_trip(self):
        value = "x" * 600
        content = txt_content(value)
        self.assertTrue(all(len(chunk) <= 257 for chunk in content.split(" ")))
        self.assertEqual(txt_value(content), value)

    def test_unquoted(self):
        self.assertEqual(txt_value("v=spf1 mx -all"), "v=spf1 mx -all")


def resolver(records):
    def resolve(name, rtype):
        return records.get((name, rtype), [])

    return resolve


SERVER = "192.0.2.25"
ZONE = {
    ("mail.example.org", "A"): [SERVER],
    ("example.org", "MX"): ["10 mail.example.org."],
    ("example.com", "MX"): ["10 mail.example.org."],
    ("_spf.sender.example", "TXT"): ['"v=spf1 ip4:198.51.100.0/24 ~all"'],
}


class SpfTest(unittest.TestCase):
    def test_mx_passes_the_server(self):
        resolve = resolver(ZONE | {("example.com", "TXT"): ['"v=spf1 mx -all"']})
        self.assertTrue(spf_passes("example.com", SERVER, resolve))
        self.assertFalse(spf_passes("example.com", "203.0.113.1", resolve))

    def test_include_and_redirect(self):
        resolve = resolver(
            ZONE
            | {
                ("example.com", "TXT"): ['"v=spf1 include:_spf.sender.example redirect=example.org"'],
                ("example.org", "TXT"): ['"v=spf1 mx -all"'],
            }
        )
        self.assertTrue(spf_passes("example.com", "198.51.100.7", resolve))
        self.assertTrue(spf_passes("example.com", SERVER, resolve))

    def test_softfail_is_not_a_pass(self):
        resolve = resolver(ZONE | {("example.com", "TXT"): ['"v=spf1 ~mx -all"']})
        self.assertFalse(spf_passes("example.com", SERVER, resolve))

    def test_counts_nested_lookups(self):
        includes = " ".join(f"include:s{i}.example" for i in range(5))
        nested = {(f"s{i}.example", "TXT"): ['"v=spf1 a mx ~all"'] for i in range(5)}
        resolve = resolver(nested | {("example.com", "TXT"): [f'"v=spf1 {includes} ip4:192.0.2.1 -all"']})
        self.assertEqual(spf_lookups("example.com", resolve), 15)

    def test_two_spf_records_fail(self):
        resolve = resolver(ZONE | {("example.com", "TXT"): ['"v=spf1 mx -all"', '"v=spf1 -all"']})
        with self.assertRaises(SpfError):
            spf_passes("example.com", SERVER, resolve)

    def test_include_without_spf_fails_before_later_terms(self):
        # A sender dropping its SPF record breaks every message, even ones `mx` would pass.
        resolve = resolver(ZONE | {("example.com", "TXT"): ['"v=spf1 include:gone.example mx -all"']})
        with self.assertRaises(SpfError):
            spf_passes("example.com", SERVER, resolve)


if __name__ == "__main__":
    unittest.main()
