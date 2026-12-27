"""The small copy of a photo an agent gets (lekora/photos.py, docs/files.md "Photos for agents")."""

import builtins
import io
import os
import random

import pytest

from lekora.hermes_files import inbound_media
from lekora.photos import PIXELS, SHORT_SIDE, SMALL_ENOUGH, agent_copy, scale_for

Image = pytest.importorskip("PIL.Image")


def picture(size, mode="RGB", seed=1):
    """Soft noise over a gradient: a busy photo (at full size, megabytes). The same every run: how small a
    random one can be made varies, now and then to just over the limit."""
    small = (size[0] // 14, size[1] // 14)
    noise = Image.frombytes("L", small, random.Random(seed).randbytes(small[0] * small[1]))
    base = Image.merge("RGB", [noise.resize(size), Image.linear_gradient("L").resize(size), noise.resize(size)])
    return base.convert(mode)


def saved(image, kind="JPEG", **options):
    out = io.BytesIO()
    image.save(out, kind, **options)
    return out.getvalue()


def opened(data):
    return Image.open(io.BytesIO(data))


def test_a_camera_photo_goes_as_a_small_upright_copy_without_its_place():
    exif = Image.Exif()
    exif[0x0112] = 6                           # held upright: stored on its side
    exif.get_ifd(0x8825)[1] = "N"              # GPS
    big = saved(picture((4032, 3024)), quality=95, exif=exif)
    assert len(big) > 1_000_000
    small, name, mime = agent_copy(big, "IMG_1.jpeg", "image/jpeg")
    assert len(small) <= SMALL_ENOUGH and (name, mime) == ("IMG_1.jpg", "image/jpeg")
    copy = opened(small)
    assert copy.height > copy.width            # turned the right way up
    assert abs(copy.width * copy.height - PIXELS) < 5000
    assert not copy.getexif()


def test_an_iphone_hdr_photo_with_two_pictures_in_it_is_made_small_too():
    photo = picture((4032, 3024))
    hdr = saved(photo, "MPO", quality=95, save_all=True, append_images=[photo.resize((1008, 756))])
    assert opened(hdr).format == "MPO"
    small, _, mime = agent_copy(hdr, "IMG_2.jpg", "image/jpeg")
    assert len(small) <= SMALL_ENOUGH and mime == "image/jpeg" and opened(small).format == "JPEG"


def test_a_see_through_screenshot_gets_a_white_background():
    image = picture((1320, 2868), "RGBA")
    image.paste((0, 0, 0, 0), (0, 0, 1320, 1400))
    small, name, _ = agent_copy(saved(image, "PNG"), "shot.png", "image/png")
    assert name == "shot.jpg" and min(opened(small).getpixel((50, 50))) > 245


def test_a_long_screenshot_stays_readable():
    assert round(1320 * scale_for(1320, 12000)) == SHORT_SIDE
    assert scale_for(800, 600) == 1.0
    width, height = (round(side * scale_for(5712, 4284)) for side in (5712, 4284))
    assert (width, height) == (1280, 960)


def test_small_moving_and_other_files_are_left_alone():
    little = saved(picture((400, 300)))
    assert agent_copy(little, "a.jpg", "image/jpeg") == (little, "a.jpg", "image/jpeg")
    frames = [picture((900, 700), seed=n) for n in range(3)]
    moving = saved(frames[0], "WEBP", save_all=True, append_images=frames[1:], quality=95)
    assert len(moving) > SMALL_ENOUGH
    assert agent_copy(moving, "a.webp", "image/webp")[0] is moving
    pdf = b"%PDF" + b"0" * 400_000
    assert agent_copy(pdf, "a.pdf", "application/pdf") == (pdf, "a.pdf", "application/pdf")


def test_a_photo_that_cant_be_made_small_still_reaches_the_agent(monkeypatch):
    broken = b"not a picture" * 40_000
    assert agent_copy(broken, "a.jpg", "image/jpeg") == (broken, "a.jpg", "image/jpeg")
    big = saved(picture((4032, 3024)), quality=95)
    real = builtins.__import__

    def no_pillow(name, *args, **kwargs):
        if name == "PIL":
            raise ImportError(name)
        return real(name, *args, **kwargs)

    monkeypatch.setattr(builtins, "__import__", no_pillow)
    assert agent_copy(big, "b.jpg", "image/jpeg")[0] is big


def test_the_agent_gets_the_copy_and_the_chat_keeps_the_original(tmp_path):
    big = saved(picture((4032, 3024)), quality=95)
    photo = tmp_path / "p.jpeg"
    photo.write_bytes(big)
    got = []

    def cache(data, name, mime):
        got.append((len(data), name, mime))
        return f"/cache/{name}", mime, "image"

    media = inbound_media("What is this?", [{"path": str(photo), "name": "p.jpeg", "mime": "image/jpeg"}], cache)
    assert media.message_kind == "photo" and media.media_urls == ["/cache/p.jpg"]
    assert got[0][0] <= SMALL_ENOUGH and got[0][1:] == ("p.jpg", "image/jpeg")
    assert photo.read_bytes() == big
