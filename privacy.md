# ProvGate Privacy Policy

ProvGate does not collect, store, or share any personal data.

The app stores your MQTT broker credentials (username and password) locally on your device using the platform's secure encrypted storage (iOS Keychain / Android Keystore). On iPhone and Android this information never leaves your device except to authenticate directly with the MQTT broker.

If you use the Apple Watch app, the iPhone app passes your saved credentials to your own paired watch, which keeps them in its Keychain. Because watchOS cannot connect to the MQTT broker directly, the watch sends them over an encrypted connection to a relay service operated by the developer on Google Cloud, which uses them only to authenticate with the MQTT broker. The relay does not store or log your credentials. For security it logs the network address of failed login attempts, and Google Cloud keeps standard request logs, which include network addresses.

No analytics, tracking, or third-party data collection of any kind is used.

**Contact:** joey.edelstein@gmail.com
