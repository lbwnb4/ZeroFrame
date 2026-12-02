use rdev::{Event, EventType};
use winapi::um::winuser::VK_PACKET;

pub fn valid_scancode(code: u32) -> bool {
    matches!(code, 0x01..=0x7f | 0xe001..=0xe07f)
}

pub fn from_event(event: &Event) -> Option<u32> {
    if event.platform_code == VK_PACKET as u32 {
        return None;
    }
    let scan = event.position_code;
    if valid_scancode(scan) {
        return Some(scan);
    }
    // Only recover missing codes. E1 sequences and the synthetic AltGr Ctrl
    // prefix must not be converted into ordinary key presses.
    if scan != 0 {
        return None;
    }
    let key = match event.event_type {
        EventType::KeyPress(key) | EventType::KeyRelease(key) => key,
        _ => return None,
    };
    rdev::usb_hid_code_to_win_scancode(event.usb_hid as _)
        .map(|code| code as u32)
        .filter(|code| valid_scancode(*code))
        .or_else(|| {
            rdev::win_scancode_from_key(key)
                .map(|code| code as u32)
                .filter(|code| valid_scancode(*code))
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use rdev::Key;

    fn event(event_type: EventType, position_code: u32, usb_hid: u32) -> Event {
        Event {
            time: std::time::SystemTime::now(),
            unicode: None,
            event_type,
            platform_code: 0,
            position_code,
            usb_hid,
            extra_data: 0,
        }
    }

    #[test]
    fn windows_mapping_recovers_a_and_m_from_physical_keys() {
        for (key, hid, scan) in [(Key::KeyA, 0x04, 0x1e), (Key::KeyM, 0x10, 0x32)] {
            assert_eq!(from_event(&event(EventType::KeyPress(key), 0, hid)), Some(scan));
            assert_eq!(from_event(&event(EventType::KeyRelease(key), 0, 0)), Some(scan));
        }
    }

    #[test]
    fn windows_mapping_keeps_physical_positions_and_extended_keys() {
        let key = EventType::KeyPress(Key::KeyA);
        assert_eq!(from_event(&event(key, 0x32, 0x04)), Some(0x32));
        assert_eq!(from_event(&event(key, 0xe01d, 0)), Some(0xe01d));
        assert_eq!(from_event(&event(key, 0x021d, 0x04)), None);
        let mut text_event = event(key, 0x32, 0x10);
        text_event.platform_code = VK_PACKET as u32;
        assert_eq!(from_event(&text_event), None);
    }

    #[test]
    fn windows_mapping_keeps_the_same_scan_code_until_release() {
        use super::super::event_to_key_events;
        use base::message_proto::KeyboardMode;

        let events = [
            (event(EventType::KeyPress(Key::KeyM), 0x32, 0x10), true),
            (event(EventType::KeyPress(Key::KeyM), 0, 0), true),
            (event(EventType::KeyRelease(Key::KeyM), 0x27, 0), false),
        ];
        for (event, down) in events {
            let mapped = event_to_key_events("windows".into(), &event, KeyboardMode::Map, Some(0));
            assert_eq!(mapped.len(), 1);
            assert_eq!(mapped[0].chr(), 0x32);
            assert_eq!(mapped[0].down, down);
        }
    }
}
