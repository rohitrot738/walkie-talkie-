# Walkie Talkie

Frequency-based push-to-talk app. Same frequency = same room. Range: 1.000 – 999.999 MHz (0.001 step, 3 decimals).

- `server.js` – Node + Socket.IO signaling server (WebRTC audio is peer-to-peer)
- `public/` – web client
- `mobile/` – Flutter mobile app

## Run
```
npm install && npm start
cd mobile && flutter create --platforms=android . && python3 patch_android.py && flutter run
```
`patch_android.py` adds the Android permissions, the foreground service (background mode) and the update installer. Set the server address in the app's "Server URL" field.

## Deploy the server (free, Render)
The app needs a public server. One-click: https://render.com/deploy?repo=https://github.com/rohitrot738/walkie-talkie- (uses `render.yaml`).
The server URL then is `https://rohitrot738-walkie.onrender.com` (the app's default; change it in the "Server URL" field if yours differs). The free plan sleeps after ~15 min idle, so the first connection can take about a minute.

## Auto-update (Android)
Every CI build is published to the `latest` release (`walkie-talkie.apk` + `version.json`). The app checks it on start/resume and installs newer builds in-app.

Updates must be signed with the same key, so add these repo secrets (Settings > Secrets and variables > Actions):
- `KEYSTORE_BASE64` - base64 of the release keystore (alias `walkie`)
- `KEYSTORE_PASSWORD` - keystore (and key) password

Without them the workflow still builds but does not publish a release.

## निजी चैनल (PIN)
फ़्रीक्वेंसी के साथ PIN डालें। जिनका PIN एक जैसा होगा, सिर्फ़ वही एक-दूसरे को सुनेंगे। बिना PIN वाला चैनल पहले जैसा खुला रहता है।
आवाज़ WebRTC (DTLS-SRTP) से एन्क्रिप्टेड जाती है। PIN सिर्फ़ यह तय करता है कि कौन किस कमरे में है; यह अलग से end-to-end encryption नहीं है।

## बिना इंटरनेट (Offline mode, Android ऐप)
1. एक फ़ोन पर हॉटस्पॉट चालू करें (मोबाइल डेटा बंद हो तब भी चलेगा) और ऐप में **Offline host** दबाएँ। यही फ़ोन सर्वर बन जाता है (`lib/lan_server.dart`, पोर्ट 8642)।
2. बाकी फ़ोन उस हॉटस्पॉट (या उसी Wi-Fi) से जुड़ें और **Offline join** दबाएँ। ऐप होस्ट को अपने-आप ढूँढ लेता है (UDP पोर्ट 8643)। न मिले, तो होस्ट पर दिख रहा `http://IP:8642` "Server URL" में डालें।
3. फ़्रीक्वेंसी और PIN पहले की तरह काम करते हैं। आवाज़ फ़ोन से फ़ोन सीधी जाती है।

दूरी हॉटस्पॉट की रेंज जितनी होगी (आम तौर पर खुले में 30–100 मीटर)।

## हार्डवेयर PTT बटन (Android ऐप)
चैनल जॉइन होने पर:
- **वॉल्यूम बटन** दबाकर रखें, तो आप बोलेंगे; छोड़ें, तो रुक जाएगा।
- **वायर्ड/ब्लूटूथ हेडसेट का बटन** एक बार दबाएँ, तो बोलना शुरू; दोबारा दबाएँ, तो बंद।

वॉल्यूम बदलना हो तो ऐप में "Volume / headset button se bolo" स्विच बंद कर दें।

## असली रेडियो से जोड़ना (Radio bridge)
`bridge/` एक छोटा प्रोग्राम है जो Raspberry Pi या PC पर चलता है और ऐप के एक चैनल को असली वॉकी-टॉकी से जोड़ता है। सेटअप: [bridge/README.md](bridge/README.md)।
