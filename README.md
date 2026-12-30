# Airborne

A voice and screen agent for the Mac. Hold a key, say what you want, and it clicks, types and answers inside your own apps, on whichever model you pick.

Airborne is my fork of [Freefall](https://github.com/walidboulanouar/freefall) by Walid Boulanouar. I started it on 17 December 2026 to make Freefall work well with Claude, and kept going once OpenAI's Skydive showed what this kind of tool should feel like.

## Where the credit goes

Walid Boulanouar and the Freefall contributors built the foundation, and by line count it is still most of what is here: the Mac app, the screen capture, the brain server, the safety gate, the model adapters, and the Windows and Linux clients. When I forked it at Freefall 0.3.0, the project was already about 140,000 lines of Python, Swift and Rust. Their commits are in this repo's history under their own names, and the MIT licence is theirs.

What I have added since is about 150 commits and about 16,700 lines across 220 files. A little over half of that is tests: 299 new Python tests and 229 new Swift tests.

So this is not a project I wrote from nothing. It is a strong open-source base that I have been pushing in one direction: an agent you can steer, afford and trust enough to leave running.

## What I changed

**Made it work properly with Claude**
- One conversation per task with prompt caching, so Claude sees what it already tried without paying for it again.
- A second, cheaper model (Haiku) compares the screen before and after, and checks the task is really done before Airborne says so.
- A list of names speech tends to get wrong ("bit warden" for Bitwarden), given to the planner with each request.

**Measured it, then fixed what the numbers showed**
- A scorecard of 18 everyday requests run against the real app, and a log of what each step did and why a task ended ([scripts/scorecard.py](scripts/scorecard.py)).
- It now says why a task stopped instead of "command failed or denied".
- It asks for approval because of what a step lands on, not because of words in the request.
- Chrome ignores clicks sent to it in the background, so those now go out as real clicks.
- Screen capture restarts when macOS ends it, and the app checks itself after the Mac wakes.

**Steering while it works**
- Talk while a task is running and it changes course: "no, the other one" corrects the task, "and then open Spotify" joins the list, and a spoken yes or no answers an approval. Steps from the old plan are dropped.

**Things Skydive does not have**
- **What a task costs**, shown in the menu bar after every task, with a running total for today.
- **Never-touch apps.** List your bank or password manager and it is left out of every frame and Airborne refuses to act in it.
- **Routines.** After a task works, say "save that as Monday report". "Do my Monday report" then replays it with no model call, and risky steps still ask.
- **A voice that talks back**, on the Mac, with nothing sent out. It speaks one sentence and stops the moment you start talking.
- **Handing work to Claude Code.** "Ask Claude Code to fix the failing test in my project" starts a coding agent in a folder you have listed. Off by default.

**Smaller things**
- More instant commands that need no model at all ("switch to Spotify", "reopen closed tab").
- The time from the end of speech to the first action is logged for every request.
- The name, the aeroplane companion and the icon.

## What is proven and what is not

I would rather say this plainly than have you find out.

- **Tests:** 5,962 Python tests and 928 Swift tests pass offline, with no network and no real input. That is the suite I inherited plus mine.
- **On the real app:** the last paid scorecard run, on 18 December 2026, completed 16 of 18 requests with a median of 6.9 seconds, for 1.4 cents in total on Claude Haiku 5.5. One failure passed on a rerun. The other waited for an approval nobody answered.
- **Not yet proven:** steering, cost, never-touch apps, routines, the Claude Code handoff, the voice changes and the wake check were built on 19 December 2026. They pass their tests, but I have not rerun the scorecard since or finished trying each one by hand. The Claude Code handoff has only run against a stand-in, never the real tool.
- **Not mine to vouch for:** the Windows and Linux clients are Freefall's previews. I have not run them, and everything I added is Mac only.

## Airborne and Skydive

Skydive is faster. It watches the screen as live video on a model OpenAI built for the job, and I cannot match that with the models I can call. It is also $100 a month or more, works with one model, sees every display with no way to hide an app, and cannot speak.

Airborne costs under a tenth of a cent a request on Haiku, runs on any model including one on your own Mac, hides what you tell it to, and talks back. Racing Skydive on clicks per minute is a losing game. Being the one you can leave on all day is not.

## Build it

macOS 14 or later on Apple silicon, the Command Line Tools (`xcode-select --install`, no Xcode needed) and Python 3.11 or later.

```bash
git clone https://github.com/evanyap7/airborne && cd airborne
make app                      # Python brain in .venv plus Airborne.app
open app/build/Airborne.app
```

Onboarding asks for three permissions and a model key. No key yet? Pick **Demo**, a scripted model that runs offline. Then hold Control and Space and talk.

```bash
make test                     # Python tests, then Swift tests
make doctor                   # what is missing, in plain words
```

There is no prebuilt Airborne download yet, so building from source is the only way in. Technical names still say `freefall`: the command, the Python package, the bundle id `ai.freefall.app` and the folder `~/.freefall`. Renaming those would break every existing setup for little gain.

## How it works

```mermaid
flowchart LR
    S[Screen stream<br/>changed frames only] --> P
    V[Voice] --> D
    D{Decision model<br/>for me? done? risky?} --> P
    P[Planner model<br/>one command per line] -->|each line as it is written| G
    D --> G
    G[Safety gate<br/>rules, risk, approval] --> E[Executor<br/>mouse and keyboard]
    E --> M[Your Mac]
    M -->|fresh frames| S
    U[You: Esc twice,<br/>or just talk] -.->|stop or steer| E
```

The Mac app (Swift) captures the screen and your voice and sends them to a brain (Python) running on your own machine. The planner writes one command per line and each line runs the moment it is complete, after the safety gate has checked it. Esc twice stops everything.

The full reference, with every mode, model, command and privacy detail, is in [MANUAL.md](MANUAL.md).

## Licence

MIT, the same as Freefall. See [LICENSE](LICENSE). The original copyright belongs to the Freefall contributors, and my changes are released under the same terms.

If you like where Airborne is going, the project that made it possible is [walidboulanouar/freefall](https://github.com/walidboulanouar/freefall).
