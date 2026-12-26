"""What the agent is told when the user cuts off a spoken reply (docs/voice.md §3)."""

import re

import pytest

from lekora.heard import heard_until, unheard_note

REPLY = ("**Good news:** the trip is booked. You fly out on Friday at nine, and the hotel is two streets "
         "from the station. Breakfast is included. One thing to know: the return flight leaves from the "
         "other airport, so plan an extra hour.")


def _quotes(note):
    return re.findall("«(.+?)»", note)


def test_the_note_marks_the_exact_point_the_reply_was_cut():
    note = unheard_note([REPLY], "Good news: the trip is booked. You fly out on Friday")
    heard, begins = _quotes(note)
    assert heard == "Good news: the trip is booked. You fly out on Friday"
    assert begins == "at nine, and the hotel is two streets…"
    assert "was never spoken" in note and "The user does not know any of it." in note
    assert "as I said" in note and "say it as new" in note


def test_a_long_heard_part_is_quoted_by_its_last_words():
    note = unheard_note([REPLY], "Good news: the trip is booked. You fly out on Friday at nine, and the hotel is two "
                                 "streets from the station. Breakfast is included.")
    heard, begins = _quotes(note)
    assert heard.startswith("…") and heard.endswith("from the station. Breakfast is included")
    assert begins.startswith("One thing to know")
    assert len(note) < 600


@pytest.mark.parametrize("left", [0, 1, 2])
def test_nothing_is_added_when_all_but_a_word_or_two_was_heard(left):
    words = REPLY.replace("*", "").split()
    assert unheard_note([REPLY], " ".join(words[:len(words) - left])) is None


def test_three_missing_words_are_worth_telling():
    assert _quotes(unheard_note([REPLY], " ".join(REPLY.replace("*", "").split()[:-3])))[1] == "an extra hour"


def test_none_of_it_heard():
    note = unheard_note([REPLY], "")
    assert "before hearing any of it" in note and "«" not in note


def test_nothing_written_since_the_user_spoke_means_nothing_was_cut_off():
    assert unheard_note([], "") is None
    assert unheard_note(["", "  "], " ") is None


def test_several_messages_in_one_turn_are_one_spoken_reply():
    parts = ["Let me check the calendar.", "You're free on Monday, but Tuesday is full until four."]
    assert _quotes(unheard_note(parts, "Let me check the calendar.")) == [
        "Let me check the calendar", "You're free on Monday, but Tuesday is full…"]
    assert _quotes(unheard_note(parts, "Let me check the calendar. You're free on")) == [
        "Let me check the calendar. You're free on", "Monday, but Tuesday is full until four"]
    assert unheard_note(parts, " ".join(parts)) is None


def test_a_reply_cut_off_earlier_and_saved_late_does_not_confuse_the_next_one():
    old, new = "The museum opens at ten and the garden", "Sure, dinner is at the place on the corner at eight."
    assert _quotes(unheard_note([old, new], "Sure, dinner is")) == [
        "Sure, dinner is", "at the place on the corner at eight"]


def test_links_and_markdown_are_matched_as_they_were_spoken():
    reply = "Have a look at [the map](https://example.com/map) first.\n\n- Take the *north* path\n- Bring water and a hat"
    heard, begins = _quotes(unheard_note([reply], "Have a look at the map first. Take the north"))
    assert heard.endswith("Take the north") and begins.startswith("path") and "Bring water" in begins


def test_a_word_said_differently_does_not_lose_the_place():
    assert _quotes(unheard_note([REPLY], "Good news: the trip is reserved. You fly out on Friday at nine"))[0] \
        .endswith("You fly out on Friday at nine")


def test_when_the_words_stop_matching_less_counts_as_heard_never_more():
    heard, begins = _quotes(unheard_note([REPLY], "Good news: the trip is something else entirely, breakfast station"))
    assert heard == "Good news: the trip is" and begins.startswith("booked. You fly out")


def test_words_that_are_not_from_this_reply_are_quoted_and_nothing_more_is_claimed():
    note = unheard_note([REPLY], "Completely different words here")
    assert _quotes(note) == ["Completely different words here"] and "Anything you wrote after that" in note


def test_a_reply_that_is_gone_from_here_is_marked_by_the_words_that_were_played():
    assert _quotes(unheard_note([], "The trip is booked")) == ["The trip is booked"]


def test_a_reply_still_being_written_is_never_all_heard():
    note = unheard_note(["The trip is booked."], "The trip is booked.", writing=True)
    assert _quotes(note) == ["The trip is booked"] and "Anything you wrote after that" in note


def test_languages_without_spaces_are_matched_by_character():
    heard, begins = _quotes(unheard_note(["旅行は予約済みです。金曜日の九時に出発します。"], "旅行は予約済みです。金曜"))
    assert heard.endswith("金曜") and begins.startswith("日の九時")


def test_a_repeated_phrase_counts_only_as_far_as_it_was_said():
    reply = "a b c d a b c d a b c d".split()
    assert heard_until(reply, "a b c d a".split()) == 5
    assert heard_until(reply, []) == 0
