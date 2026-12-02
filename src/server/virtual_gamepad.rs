use base::message_proto::VirtualGamepad;
use hbb_common::log;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use vigem_client::{Client, TargetId, XButtons, XGamepad, Xbox360Wired};

#[derive(Default)]
struct State {
    stopped: bool,
    pending: Option<XGamepad>,
}

pub(super) struct Gamepad(Arc<(Mutex<State>, Condvar)>);

pub(super) fn available() -> bool {
    Client::connect().is_ok()
}

impl Gamepad {
    pub(super) fn start() -> std::io::Result<Self> {
        let state = Arc::new((Mutex::new(State::default()), Condvar::new()));
        let worker = state.clone();
        std::thread::Builder::new()
            .name("virtual-gamepad".into())
            .spawn(move || {
                if let Err(error) = run(&worker) {
                    log::warn!("Virtual gamepad ended: {error}");
                }
            })?;
        Ok(Self(state))
    }

    pub(super) fn submit(&self, frame: VirtualGamepad) {
        let axis = |value: i32| value.clamp(i16::MIN.into(), i16::MAX.into()) as i16;
        self.send(XGamepad {
            buttons: XButtons {
                raw: (frame.buttons & 0xf3ff) as u16,
            },
            left_trigger: frame.left_trigger.min(255) as u8,
            right_trigger: frame.right_trigger.min(255) as u8,
            thumb_lx: axis(frame.left_x),
            thumb_ly: axis(frame.left_y),
            thumb_rx: axis(frame.right_x),
            thumb_ry: axis(frame.right_y),
        });
    }

    pub(super) fn neutral(&self) {
        self.send(XGamepad::default());
    }

    fn send(&self, frame: XGamepad) {
        let (state, ready) = &*self.0;
        state.lock().unwrap().pending = Some(frame);
        ready.notify_one();
    }
}

impl Drop for Gamepad {
    fn drop(&mut self) {
        let (state, ready) = &*self.0;
        state.lock().unwrap().stopped = true;
        ready.notify_one();
    }
}

fn run((state, ready): &(Mutex<State>, Condvar)) -> Result<(), vigem_client::Error> {
    let client = Client::connect()?;
    let mut target = Xbox360Wired::new(client, TargetId::XBOX360_WIRED);
    target.plugin()?;
    target.wait_ready()?;
    loop {
        let (mut state, timeout) = ready
            .wait_timeout_while(state.lock().unwrap(), Duration::from_secs(2), |state| {
                !state.stopped && state.pending.is_none()
            })
            .unwrap();
        if state.stopped {
            return Ok(());
        }
        let frame = state.pending.take();
        drop(state);
        if let Some(frame) = frame.or_else(|| timeout.timed_out().then(XGamepad::default)) {
            target.update(&frame)?;
        }
    }
}
