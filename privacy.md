# ProvGate Privacy Policy

ProvGate has no ads, analytics or tracking, and we do not sell your data.

The app stores your MQTT broker credentials (username and password) locally on your device using the platform's secure encrypted storage (iOS Keychain / Android Keystore). The iPhone and Android phone apps send this information only to the MQTT broker, to log in, and to your own paired watch if you use the watch app.

If you use the Apple Watch or Wear OS app, the phone app can pass your saved credentials to your own paired watch, which keeps them in its secure storage (Keychain or Android Keystore). The watch does not connect to the MQTT broker directly. It sends them over an encrypted connection to a relay service operated by the developer on Google Cloud, which uses them only to authenticate with the MQTT broker. The relay does not store or log your credentials.

Like most online services, the servers the apps connect to receive your device's network (IP) address. The watch relay's logs, which include IP addresses, are used only for security and troubleshooting, and are deleted after 30 days. The phone apps connect to our message broker, EMQX Cloud, which may keep its own connection logs.

## Deleting your data

To ask for your ProvGate data to be deleted, email the address below. We will delete any data we hold that we can identify as yours. Relay logs, which include IP addresses, are deleted automatically after 30 days. To remove the login saved on your phone or watch, log out in the app on each device.

**Contact:** joey.edelstein@gmail.com
