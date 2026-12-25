from iossfp.client import iossfp

device = iossfp("127.0.0.1")
device.show_alert_box("IOS-SFP Demo", "This is an AlertBox and will disappear in 3 seconds", 3)
device.disconnect()