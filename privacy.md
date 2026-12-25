# ProvGate Privacy Policy

ProvGate does not use your data for advertising, analytics or tracking, and does not sell it. The only data kept outside your devices is the network address information described below.

The app stores your MQTT broker credentials (username and password) locally on your device using the platform's secure encrypted storage (iOS Keychain / Android Keystore). The iPhone and Android phone apps send this information only to the MQTT broker, to log in, and to your own paired watch if you use the watch app.

If you use the Apple Watch or Wear OS app, the phone app can pass your saved credentials to your own paired watch, which keeps them in its secure storage (Keychain or Android Keystore). The watch does not connect to the MQTT broker directly. It sends them over an encrypted connection to a relay service operated by the developer on Google Cloud, which uses them only to authenticate with the MQTT broker. The relay does not store or log your credentials. For security it logs the network address of failed login attempts, and Google Cloud keeps standard request logs, which include network addresses.

No analytics, tracking, or third-party data collection of any kind is used.

**Contact:** joey.edelstein@gmail.com
