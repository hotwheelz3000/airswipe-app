import SwiftUI

// Added in hotwheelz3000/airswipe-app.

/// A row with a title and what it means below it.
struct About: View {
    let title: String
    let text: String
    init(_ title: String, _ text: String) { self.title = title; self.text = text }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(Look.ink)
            Text(text).font(.subheadline).foregroundStyle(Look.soft).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6).accessibilityElement(children: .combine)
    }
}

/// What can be said, by what it is for.
struct CommandsPage: View {
    var body: some View {
        Form {
            Group {
                Section {
                    About("“Stop” or “cancel”", "Ends the task. Airswipe keeps listening.")
                    About("“Mic off”", "Turns the microphone off and closes Airswipe.")
                    About("“Do that again”", "Repeats your last command.")
                } header: { Head("Airswipe") }
                Section {
                    About("“Open Spotify”", "Opens an app. One it doesn’t know is learned the first time.")
                    About("“Close” or “close Spotify”", "Goes to the Home Screen.")
                    About("“Last app”", "Goes to the app you used before.")
                    About("“Go home” or “go back”", "Goes to the Home Screen, or back a page.")
                } header: { Head("Apps") }
                Section {
                    About("“Scroll down a little”", "Also “scroll up” and “scroll to the top”.")
                    About("“Tap Library”", "Taps what has that name.")
                    About("“Type I’m on my way”", "Types where the cursor is. It doesn’t send.")
                } header: { Head("On the screen") }
                Section {
                    About("“Pause” or “resume”", "For what plays in any app.")
                    About("“Next song” or “previous song”", "Skips while something plays.")
                    About("“Volume up” or “turn it down a little”", "Presses the volume buttons.")
                } header: { Head("Music and podcasts") }
                Section {
                    About("“Hey Siri, set a timer for 10 minutes”", "Hands it to Siri. Wait for the sound before you go on.")
                    About("“When I say good night, open Spotify, then go home”", "Adds a phrase of your own.")
                    About("“Open my messages with Sam and type hey”", "Anything else goes to the AI, which takes a few seconds for each step.")
                } header: { Head("More") } footer: { Foot("Except for the last one, these run on the phone, without the AI. If one can’t, the AI tries. While something plays, only what starts like a command counts.") }
            }
            .listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("What you can say")
    }
}

struct HelpPage: View {
    var body: some View {
        Form {
            Group {
                Section {
                    About("It closes as soon as it opens", "This happens after the iPhone restarts. Connect LocalDevVPN, open StikDebug for a minute, then open Airswipe.")
                    About("It asks for your passcode", "iOS asks this when Airswipe starts. In the iPhone’s Settings, under Developer, turn on Enable UI Automation. Closing Airswipe less often can help too.")
                    About("“Automation Running” is on the screen", "iOS shows it while Airswipe is open. Say “mic off” and it goes away.")
                } header: { Head("Opening") }
                Section {
                    About("It stopped hearing you", "Press the Action button. Dictation, calls and Siri take the microphone for a while.")
                    About("It reacts to shows or music", "Turn on Echo cancellation. If that isn’t enough, turn on “Say computer while audio plays”.")
                    About("It gets a name wrong", "Add the name to Vocabulary.")
                    About("Siri answers without a voice", "In the iPhone’s Settings, under Siri, set Siri Responses to Prefer Spoken Responses.")
                } header: { Head("Listening") }
                Section {
                    About("What leaves the phone", "While the microphone is on, what it hears becomes text on the phone. What counts as a request goes to your AI provider, with pictures of the screen during a task.")
                } header: { Head("Privacy") }
            }
            .listRowBackground(Look.surface).listRowSeparatorTint(Look.line)
        }
        .rows().page("Help")
    }
}
