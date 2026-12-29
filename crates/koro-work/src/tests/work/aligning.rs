//! Recordings of the user: they are converted, and then the words of the text are found in them.

use super::*;

/// Enough words for the whole text to count, and the first of them for half of it.
const SPOKEN: &str = "One two three four five six seven eight nine ten eleven twelve.";
const HALF: &str = "One two three four five six";
const FORMAT: RecordingFormat = RecordingFormat { tempo: 1.0, bit_rate: 64_000, is_stereo: false };

impl App {
    fn choose(&self, entry: Uuid, recording: &str) {
        self.choose_with(entry, recording, FORMAT);
    }

    fn choose_with(&self, entry: Uuid, recording: &str, format: RecordingFormat) {
        let file = self.root.path().join("theirs.mp3");
        fs::write(&file, recording).unwrap();
        self.library.choose_file(entry, &file, "theirs.mp3", format, None).unwrap();
    }

    fn align(&self, entries: &[Uuid]) -> u32 {
        self.library.align(entries, &[], &self.versions()).unwrap()
    }

    /// An entry with a recording that is to be aligned.
    fn recorded(&self, text: &str, recording: &str) -> Uuid {
        let entry = self.entry(text);
        self.choose(entry, recording);
        assert_eq!(self.align(&[entry]), 1);
        entry
    }

    /// The words of the text that have a time.
    fn heard(&self, entry: Uuid) -> Vec<String> {
        let text: Vec<u16> = self.library.text(entry).unwrap().unwrap().1.encode_utf16().collect();
        let said = |word: TimedWord| &text[word.start_offset as usize..word.end_offset as usize];
        self.library.words(entry).unwrap().into_iter().map(|word| String::from_utf16(said(word)).unwrap()).collect()
    }

    fn recording_of(&self, entry: Uuid) -> Option<String> {
        match self.library.entry(entry).unwrap().audio_origin? {
            AudioOrigin::UserFile { name } => Some(name),
            AudioOrigin::Generated { .. } => None,
        }
    }

    fn has_chosen(&self, entry: Uuid) -> bool {
        self.library.track(entry).unwrap().unwrap().has_chosen_file
    }

    #[track_caller]
    fn assert_clean(&self) {
        assert_eq!(fs::read_dir(self.library.place_to_make("")).unwrap().count(), 0);
    }
}

#[test]
fn a_recording_is_converted_and_its_words_are_found() {
    let app = app();
    let entry = app.recorded(SPOKEN, SPOKEN);
    assert_eq!(app.state(entry), Some(JobState::Waiting));
    app.run();
    assert_eq!((app.recording_of(entry), app.state(entry)), (Some("theirs.mp3".into()), None));
    assert_eq!((app.heard(entry).len(), app.has_chosen(entry)), (12, false));
    assert_eq!(app.counts(), [1, 1, 0]);
    app.assert_clean();
    let percents = app.encoders.lock().unwrap().percents.clone();
    assert!(percents.is_sorted() && percents.contains(&20) && percents.contains(&60) && percents.contains(&100));
}

#[test]
fn the_directives_of_the_text_are_followed() {
    let app = app();
    let text = format!(
        "{{skip: \"0:05\"}}\n{{ignore: \"0:30-1:00\"}}\n{SPOKEN}\n\n{{unspoken}}\nWords one two\n{{endunspoken}}\n"
    );
    let entry = app.entry(&text);
    let format = RecordingFormat { tempo: 1.5, bit_rate: 96_000, is_stereo: true };
    app.choose_with(entry, &format!("{SPOKEN} Words"), format);
    app.align(&[entry]);
    app.run();
    assert_eq!(app.heard(entry).len(), 12, "the words that are not spoken were not looked for");
    let state = app.encoders.lock().unwrap();
    assert_eq!(state.conversions, [Conversion { skip: 5.0, format }]);
    // In the final file, which is faster.
    assert_eq!(state.ignored, vec![20.0..40.0]);
}

#[test]
fn words_that_the_recording_leaves_out_get_no_time() {
    let app = app();
    let entry = app.recorded(&format!("{SPOKEN} Here it stopped."), SPOKEN);
    app.run();
    assert_eq!(app.heard(entry).last().unwrap(), "twelve");
}

#[test]
fn a_recording_of_something_else_changes_nothing() {
    let app = app();
    let entry = app.entry(SPOKEN);
    app.install(entry, "Teddy");
    app.choose(entry, "One day in another book.");
    app.align(&[entry]);
    app.run();
    assert_eq!(app.state(entry), Some(JobState::Failed(JobFailure::OtherRecording)));
    assert_eq!((app.voice_of(entry).as_str(), app.has_chosen(entry)), ("Teddy", true));
    app.assert_clean();
    // The right one takes the place of it.
    app.choose(entry, SPOKEN);
    app.align(&[entry]);
    app.run();
    assert!(app.recording_of(entry).is_some());
}

#[test]
fn what_cannot_be_done_is_told_and_the_next_one_follows() {
    let app = app();
    let silent = app.recorded("{unspoken}\nNothing here.\n{endunspoken}\n", SPOKEN);
    let broken = app.recorded(SPOKEN, SPOKEN);
    let next = app.recorded(HALF, HALF);
    app.at("the conversion goes on", |app| app.encoders.lock().unwrap().answers.push(Ok(())));
    app.run();
    assert_eq!(app.state(silent), Some(JobState::Failed(JobFailure::NothingToSay)));
    assert_eq!(app.state(broken), Some(JobState::Failed(JobFailure::Other("it cannot be converted".into()))));
    assert!(app.recording_of(next).is_some());
    app.library.retry_job(broken).unwrap();
    app.run();
    assert!(app.recording_of(broken).is_some());
}

#[test]
fn a_mistake_in_the_directives_that_came_later_fails_the_job() {
    let app = app();
    let entry = app.recorded(SPOKEN, SPOKEN);
    app.edit(entry, &format!("{{skip: \"five\"}}\n{SPOKEN}"));
    app.run();
    let state = app.state(entry);
    assert!(
        matches!(&state, Some(JobState::Failed(JobFailure::Directives(reason))) if reason.contains("five")),
        "{state:?}"
    );
}

#[test]
fn it_needs_the_space_of_the_final_file() {
    let app = app();
    let entry = app.recorded(SPOKEN, SPOKEN);
    app.encoders.lock().unwrap().is_full = true;
    app.run();
    // 30 seconds with 64 kbit/s, half as much again.
    assert_eq!(app.state(entry), Some(JobState::Failed(JobFailure::NoSpace { needed: 360_000 })));
    assert_eq!(app.counts(), [1, 0, 1]);
    app.assert_clean();
}

#[test]
fn a_copy_needs_the_space_of_its_recording() {
    let app = app();
    let entry = app.recorded(SPOKEN, SPOKEN);
    *app.copy_size.lock().unwrap() = Some(1_000);
    app.encoders.lock().unwrap().is_full = true;
    app.run();
    assert_eq!(app.state(entry), Some(JobState::Failed(JobFailure::NoSpace { needed: 1_500 })));
}

/// It starts over then: nothing of it is kept.
#[test]
fn listening_interrupts_it_and_it_starts_over() {
    for moment in ["the conversion goes on", "the aligner listens"] {
        let app = app();
        let entry = app.recorded(SPOKEN, SPOKEN);
        app.at(moment, |app| app.listens(true));
        assert!(app.step());
        assert!(!app.step());
        assert_eq!((app.state(entry), app.has_audio(entry)), (Some(JobState::Waiting), false));
        app.assert_clean();
        app.listens(false);
        app.run();
        assert!(app.recording_of(entry).is_some());
        assert_eq!(app.counts()[0], 2);
    }
}

#[test]
fn one_asked_for_by_itself_goes_before_the_chapters() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    let recorded = app.entry(SPOKEN);
    app.choose(recorded, SPOKEN);
    app.generate(&[one, two]);
    app.at("Gamma", move |app| {
        app.align(&[recorded]);
    });
    app.step();
    app.step();
    assert!(app.recording_of(recorded).is_some() && !app.has_audio(one));
    app.run();
    app.assert_whole(one);
    app.assert_whole(two);
}

/// Whoever pressed Play waits for nothing else, also when that was asked for by itself.
#[test]
fn what_the_user_waits_to_hear_interrupts_every_other_job() {
    for moment in ["Gamma", "the aligner listens"] {
        let app = app();
        let other = if moment == "Gamma" { app.entry(ONE) } else { app.recorded(SPOKEN, SPOKEN) };
        if moment == "Gamma" {
            app.generate(&[other]);
        }
        let awaited = app.recorded(HALF, HALF);
        app.at(moment, move |app| app.models.engine().set_awaited(Some(awaited)));
        app.step();
        app.step();
        assert!(app.recording_of(awaited).is_some() && !app.has_audio(other), "{moment}");
        app.run();
        assert!(app.has_audio(other));
    }
}

#[test]
fn a_model_that_comes_for_the_listener_interrupts_what_runs() {
    let app = app();
    let aligner = app.root.path().join("Models/aligner");
    fs::remove_dir(&aligner).unwrap();
    let (other, awaited) = (app.entry(ONE), app.recorded(HALF, HALF));
    app.again(other, "Anna");
    app.models.engine().set_awaited(Some(awaited));
    app.at("Gamma", move |_| fs::create_dir(&aligner).unwrap());
    app.step();
    app.step();
    assert!(app.recording_of(awaited).is_some() && !app.has_audio(other));
}

/// The place in the line is that of the listener, and not of the job.
#[test]
fn whom_the_user_left_waits_in_line_again() {
    let app = app();
    let entries = [(); 3].map(|()| app.recorded(SPOKEN, SPOKEN));
    app.models.engine().set_awaited(Some(entries[2]));
    app.models.engine().set_awaited(None);
    app.step();
    assert_eq!(entries.map(|entry| app.has_audio(entry)), [true, false, false]);
    app.models.engine().set_awaited(Some(entries[2]));
    app.step();
    assert_eq!(entries.map(|entry| app.has_audio(entry)), [true, false, true]);
}

#[test]
fn a_failed_one_that_is_tried_again_for_the_listener_comes_first() {
    let app = app();
    let entries = [(); 2].map(|()| app.entry(SPOKEN));
    app.choose(entries[0], SPOKEN);
    app.choose(entries[1], "One day in another book.");
    app.align(&entries);
    app.models.engine().set_awaited(Some(entries[1]));
    app.step();
    assert_eq!(app.state(entries[1]), Some(JobState::Failed(JobFailure::OtherRecording)));
    assert!(!app.has_audio(entries[0]));
    app.library.retry_job(entries[1]).unwrap();
    app.step();
    assert_eq!(app.state(entries[1]), Some(JobState::Failed(JobFailure::OtherRecording)));
    assert!(!app.has_audio(entries[0]));
    app.step();
    assert!(app.has_audio(entries[0]));
}

#[test]
fn what_changes_meanwhile_ends_it_at_once() {
    type Change = fn(&App, Uuid);
    let changes: [(Change, bool); 5] = [
        (|app, entry| app.cancel(entry), false),
        (|app, entry| app.library.forget_file(entry).unwrap(), false),
        (|app, entry| app.library.delete_entry(entry).unwrap(), false),
        (|app, entry| app.choose(entry, "another"), false),
        (|app, entry| app.edit(entry, &format!("{{skip: \"0:02\"}}\n{SPOKEN}")), true),
    ];
    for (change, goes_on) in changes {
        for moment in ["the conversion goes on", "the aligner listens"] {
            let app = app();
            let entry = app.recorded(SPOKEN, SPOKEN);
            app.at(moment, move |app| change(app, entry));
            app.step();
            let has_audio = || app.library.entry(entry).is_ok_and(|entry| entry.audio != AudioState::None);
            assert!(!has_audio());
            app.assert_clean();
            app.run();
            assert_eq!(has_audio(), goes_on);
        }
    }
}

#[test]
fn without_the_aligner_it_waits_and_speech_goes_on() {
    let app = app();
    let aligner = app.root.path().join("Models/aligner");
    fs::remove_dir(&aligner).unwrap();
    let entry = app.recorded(SPOKEN, SPOKEN);
    let spoken = app.entry(ONE);
    app.generate(&[spoken]);
    app.run();
    app.assert_whole(spoken);
    assert_eq!(app.state(entry), Some(JobState::NoModel { model: "aligner".into() }));
    fs::create_dir(&aligner).unwrap();
    app.run();
    assert!(app.recording_of(entry).is_some());
}

/// One model is in memory at a time, and each is loaded again when it is needed.
#[test]
fn speaking_and_aligning_take_turns() {
    let app = app();
    let (one, two) = (app.entry(ONE), app.entry(TWO));
    app.generate(&[one]);
    let recorded = app.recorded(SPOKEN, SPOKEN);
    app.generate(&[two]);
    app.run();
    app.assert_whole(one);
    app.assert_whole(two);
    assert!(app.recording_of(recorded).is_some());
}

/// Nothing tells it afterwards: the text is again what the job began with.
#[test]
fn directives_that_were_changed_only_for_a_moment_are_not_followed() {
    let app = app();
    let with = |skip: u32| format!("{{skip: \"0:0{skip}\"}}\n{SPOKEN}");
    let entry = app.recorded(&with(5), SPOKEN);
    let (other, back) = (with(9), with(5));
    app.at("the job begins", move |app| app.edit(entry, &other));
    app.at("the converter opens", move |app| app.edit(entry, &back));
    app.step();
    assert!(app.recording_of(entry).is_none());
    app.edit(entry, &with(5));
    app.run();
    assert!(app.recording_of(entry).is_some());
    assert_eq!(app.encoders.lock().unwrap().conversions.last().unwrap().skip, 5.0);
}
