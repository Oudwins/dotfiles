---
name: whatsapp-media
description: use when a WhatsApp message has media (an image, sticker, video, audio or voice note), or to send one over WhatsApp
---

# WhatsApp media

Media passes through the temp bucket (the temp-bucket skill), which `rc`
reaches through the alias `s3`.

## Receiving

A message with `media` set has a file attached. Call `get_media` with its
`seq`, then download the key it returns and look at, or transcribe, the file:

```bash
rc get s3/temp/<key> ./photo.jpg
```

## Sending

Call `send_message` with `media` and `as` (image, sticker, video, audio or
voice for a voice note). Any format works; it is converted for WhatsApp.
`text` is the caption of an image or video.

- A file of yours: `rc put ./reply.ogg s3/temp/hermes/reply.ogg`, then
  `media: "s3:hermes/reply.ogg"`.
- A public file: `media: "https://..."`.
- A received file: `media: "message:<seq>"`.
