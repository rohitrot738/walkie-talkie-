# Radio bridge: ऐप का चैनल ↔ असली वॉकी-टॉकी

यह प्रोग्राम ऐप के एक चैनल (जैसे 146.500, चाहें तो PIN के साथ) से जुड़ता है:
- **ऐप → रेडियो:** चैनल पर कोई बोले, तो ब्रिज रेडियो का PTT दबाता है और आवाज़ साउंड कार्ड से रेडियो के माइक में भेजता है।
- **रेडियो → ऐप:** रेडियो से आवाज़ आए, तो ब्रिज उसे VOX से पकड़ता है और चैनल पर भेज देता है। ऐप वालों को "Someone is talking..." दिखेगा।

यह ऑनलाइन सर्वर (Render) और ऑफ़लाइन होस्ट फ़ोन (`http://IP:8642`), दोनों के साथ चलता है।

> ⚠️ **कानूनी बात:** असली फ़्रीक्वेंसी पर ट्रांसमिट करने के लिए भारत में **WPC का amateur (हैम) लाइसेंस (ASOC)** चाहिए, और सिर्फ़ उन्हीं बैंड पर जिनकी लाइसेंस अनुमति देता है (जैसे 144–146 MHz, 434–438 MHz)। बिना लाइसेंस, या पुलिस/एयरलाइन/मोबाइल जैसी फ़्रीक्वेंसी पर ट्रांसमिट करना अपराध है। रेडियो से जुड़े ब्रिज को अपने कॉल-साइन के साथ और नियमों के अनुसार ही चलाएँ।

## ज़रूरी सामान
- Raspberry Pi 4/5 (या कोई भी Linux PC) और इंटरनेट (ऑफ़लाइन मोड में होस्ट फ़ोन का हॉटस्पॉट)
- रेडियो, जैसे Baofeng UV-5R
- रेडियो-ऑडियो इंटरफ़ेस, इनमें से कोई एक:
  - **AIOC** (All-In-One-Cable): Baofeng के K-प्लग में सीधे लगता है; साउंड कार्ड और PTT दोनों देता है
  - **Digirig**: साउंड कार्ड और सीरियल PTT
  - सस्ता USB साउंड कार्ड + रेडियो का अपना VOX (PTT कंट्रोल की ज़रूरत नहीं)

## इंस्टॉल
```
sudo apt install -y chromium nodejs npm      # Raspberry Pi OS पर पैकेज का नाम chromium-browser भी हो सकता है
cd bridge && npm install
```

## चलाना
```
SERVER_URL=https://rohitrot738-walkie.onrender.com FREQ=146.500 \
PTT_MODE=serial SERIAL_PORT=/dev/ttyACM0 PTT_LINE=dtr \
INPUT_DEVICE=AIOC OUTPUT_DEVICE=AIOC \
node bridge.js
```

| सेटिंग | मतलब | डिफ़ॉल्ट |
|---|---|---|
| `SERVER_URL` | वॉकी सर्वर, या ऑफ़लाइन होस्ट `http://IP:8642` | Render वाला URL |
| `FREQ`, `PIN` | किस चैनल से जुड़ना है | `146.500`, कोई PIN नहीं |
| `PTT_MODE` | `vox` (रेडियो का अपना VOX), `serial` (RTS/DTR लाइन), `cmd` (कोई भी कमांड) | `vox` |
| `SERIAL_PORT`, `PTT_LINE` | `serial` मोड के लिए। AIOC: `/dev/ttyACM0` + `dtr`; Digirig: `/dev/ttyUSB0` + `rts` | `rts` |
| `PTT_ON_CMD`, `PTT_OFF_CMD` | `cmd` मोड के लिए, जैसे GPIO: `pinctrl set 17 op dh` / `pinctrl set 17 op dl` | |
| `INPUT_DEVICE`, `OUTPUT_DEVICE` | साउंड कार्ड के नाम का कोई हिस्सा (न मिले तो लॉग में सारे नाम दिखेंगे) | सिस्टम डिफ़ॉल्ट |
| `VOX_DB` | रेडियो की आवाज़ इस लेवल (dBFS) से ऊपर हो, तो चैनल पर भेजें | `-45` |
| `VOX_HANG_MS` | इतनी देर चुप रहे, तो चैनल छोड़ दें | `800` |
| `MAX_TX_SEC` | एक बार में ज़्यादा से ज़्यादा ट्रांसमिट (दोनों तरफ़), अटका कैरियर रोकने के लिए | `60` |
| `TX_TAIL_MS` | चैनल चुप होने के बाद रेडियो PTT कितनी देर और दबा रहे | `300` |
| `TURN_URL`, `TURN_USER`, `TURN_PASS` | TURN सर्वर (मोबाइल नेटवर्क वालों तक आवाज़ पहुँचाने के लिए) | कोई नहीं |
| `SHOW_LEVEL=1` | हर सेकंड इनपुट लेवल दिखाए, ताकि `VOX_DB` सही सेट हो सके | |
| `CHROMIUM_PATH` | Chromium कहीं और इंस्टॉल हो तो उसका पाथ | अपने-आप ढूँढता है |

### VOX सेट करना
1. `SHOW_LEVEL=1` के साथ चलाएँ।
2. रेडियो पर कोई न बोले, तब का लेवल देखें (जैसे -70) और कोई बोले तब का (जैसे -25)।
3. `VOX_DB` इन दोनों के बीच रखें (जैसे -45)।
4. रेडियो का squelch चालू रखें, नहीं तो शोर से VOX खुल जाएगा।

### Pi बूट होते ही चलाना (systemd)
`/etc/systemd/system/walkie-bridge.service`:
```
[Unit]
After=network-online.target sound.target
[Service]
WorkingDirectory=/home/pi/walkie-talkie-/bridge
Environment=SERVER_URL=https://rohitrot738-walkie.onrender.com FREQ=146.500 PTT_MODE=serial SERIAL_PORT=/dev/ttyACM0 PTT_LINE=dtr
ExecStart=/usr/bin/node bridge.js
Restart=always
User=pi
[Install]
WantedBy=multi-user.target
```
फिर `sudo systemctl enable --now walkie-bridge`।

## फ़ोन कॉल से चैनल (SIP, टेस्ट नहीं किया गया)
यही ब्रिज फ़ोन लाइन से भी जुड़ सकता है: रेडियो की जगह एक SIP सॉफ़्टफ़ोन लगाएँ, जिसकी आवाज़ एक वर्चुअल साउंड कार्ड से होकर आए-जाए।
1. `sudo modprobe snd-aloop` से वर्चुअल साउंड कार्ड बनाएँ (Loopback)।
2. `baresip` इंस्टॉल करें, उसमें अपना SIP अकाउंट (किसी भी VoIP प्रोवाइडर का) डालें, auto-answer चालू करें, और ऑडियो `Loopback` डिवाइस पर सेट करें।
3. ब्रिज को `PTT_MODE=vox INPUT_DEVICE=Loopback OUTPUT_DEVICE=Loopback` से चलाएँ।

अब उस नंबर पर कॉल करने वाला चैनल सुन सकेगा, और जब वह बोलेगा, तो उसकी आवाज़ VOX से चैनल पर जाएगी। यह तरीका इस प्रोजेक्ट में अभी टेस्ट नहीं हुआ है।

## टेस्ट (बिना हार्डवेयर)
`FAKE_AUDIO=1` के साथ ब्रिज माइक की जगह एक बीप टोन इस्तेमाल करता है, और `PTT_MODE=cmd PTT_ON_CMD="echo ON" PTT_OFF_CMD="echo OFF"` से PTT सिर्फ़ लॉग होता है।
