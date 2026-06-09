"""Carrier IVR bots — speech/DTMF state machines per carrier.

Forked from `faxdaddy-source/services/bots.py`. The bot returns one of:
  - a digit string ("1", "12345…")  → DTMF keypress
  - a phrase string ("dental")       → spoken reply
  - "hang_up"                        → end the call
  - None                             → keep listening
"""

import time


class InsuranceBot:
    def __init__(self, config):
        self.member_id = (config or {}).get("member_id")
        self.dob = (config or {}).get("dob")
        self.tax_id = (config or {}).get("tax_id")
        self.fax_number = (config or {}).get("fax_number")
        self.npi = (config or {}).get("npi")

    def handle_transcription(self, transcription):
        raise NotImplementedError

    def get_speech_timeout(self):
        return "auto"

    @staticmethod
    def _digits_to_words(s):
        digit_to_word = {
            "0": "zero", "1": "one", "2": "two", "3": "three", "4": "four",
            "5": "five", "6": "six", "7": "seven", "8": "eight", "9": "nine",
        }
        return " ".join(digit_to_word[d] for d in s if d in digit_to_word)


class AetnaBot(InsuranceBot):
    def handle_transcription(self, t):
        if "npi" in t or "tax id" in t:
            return self.npi
        if "say yes" in t or "is correct" in t:
            return "1"
        if "just a moment" in t or "one moment" in t:
            return None
        if "claim" in t and "benefit" in t:
            return "2"
        if "patient id" in t or "aetna id" in t:
            return self.member_id
        if "date of birth" in t:
            return (self.dob or "").replace("/", "")
        if "via fax" in t or "faxed" in t:
            return "2"
        if "fax it" in t:
            return "3"
        if "area code" in t or "fax number" in t:
            return self.fax_number
        if "add another patient" in t or "send it" in t:
            return "2"
        if "i'll fax you" in t:
            return None
        if "alright" in t or "i'll process" in t:
            return "hang_up"
        return "1"


class AmeritasBot(InsuranceBot):
    def get_speech_timeout(self):
        return 1

    def handle_transcription(self, t):
        if "plan member" in t and "provider" in t:
            return "2"
        if "regarding a claim" in t:
            return "1"
        if ("member id" in t and "social security number" in t) or "identification number" in t:
            return self.member_id
        if "date of birth" in t:
            return (self.dob or "").replace("/", "")
        if "dental information" in t or "one for dental" in t:
            return "1"
        if "benefit information" in t:
            return "1"
        if "order benefits by fax" in t:
            return "6"
        if "dental benefit" in t:
            return "6"
        if "patient specific information" in t:
            return "1"
        if "enter your fax number" in t:
            return self.fax_number
        if "is correct" in t:
            return "1"
        if "one moment" in t or "please hold" in t or "processed shortly" in t:
            time.sleep(5)
            return None
        if "additional benefit" in t or "agent" in t:
            return "hang_up"
        return "1"


class CignaBot(InsuranceBot):
    def handle_transcription(self, t):
        if "yes" in t or "correct" in t or "right" in t:
            return "yes"
        if "member id" in t or "social security" in t:
            return "".join(c for c in (self.member_id or "") if c.isdigit())
        if "date of birth" in t:
            return self.dob
        if "customer" in t or "provider" in t:
            return "provider"
        if "tax id" in t:
            return self._digits_to_words(self.tax_id or "")
        if "eligibility" in t:
            return "eligibility"
        if "purpose of the call" in t:
            return "fax my insurance"
        if "dental" in t:
            return "dental"
        if "fax number" in t:
            return self.fax_number
        return None


class DeltaBot(InsuranceBot):
    def handle_transcription(self, t):
        # Language selection menu (Delta MA + several other Delta regions):
        #   "to continue your call in english please press 1 now"
        # We MUST press 1 or the carrier drops the call after ~45 seconds.
        if "english" in t and ("press" in t or "1" in t):
            return "1"
        if "for english" in t or "para espanol" in t or "para espa" in t:
            return "1"

        if "thank you for calling delta dental" in t:
            return None
        if "dental provider" in t and "insured member" in t:
            return "dental provider"
        if "longer than average wait time" in t:
            return None
        if "main menu" in t:
            return "fast fax"
        if "tax id" in t:
            return self.tax_id
        if "non-contract" in t or "premier" in t:
            return "delta ppo premier"
        if "that was" in t or "right" in t:
            return "yes"
        if "how would you like to receive this information" in t:
            return "by fax"
        if "date of birth" in t:
            return self.dob
        if "member id" in t or "social security" in t:
            return self.member_id
        if "fax number" in t:
            return self.fax_number
        if "another patient" in t:
            return "no"
        return None


_BOTS = {
    "AETNA": AetnaBot,
    "AMERITAS": AmeritasBot,
    "CIGNA": CignaBot,
    "DELTA": DeltaBot,
}


def get_bot(insurance_type, config):
    cls = _BOTS.get((insurance_type or "").upper())
    return cls(config) if cls else None
