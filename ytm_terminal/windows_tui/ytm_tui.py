"""Pure #000000 AMOLED Terminal UI for YouTube & YouTube Music."""

from __future__ import annotations

import threading
from typing import Literal

from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Horizontal, Vertical
from textual.widgets import Input, Label, ListItem, ListView, Static

from ytm_backend import AudioPlayerProcess, LocalStore, Track, YtmBackend

TabName = Literal["feed", "search", "queue", "saved"]


class TrackRow(ListItem):
    """Single terminal row representing a playable track."""

    def __init__(
        self,
        track: Track,
        index: int,
        is_current: bool,
        is_fav: bool,
    ) -> None:
        prefix = "▶ " if is_current else f"{index + 1:02d}"
        fav = "★" if is_fav else "☆"
        dur = track.formatted_duration
        text = (
            f" {prefix}  {track.title} — {track.artist} "
            f"[{track.source_type}]   {dur}  {fav}"
        )
        super().__init__(Label(text, markup=False))
        self.track = track
        if is_current:
            self.add_class("current-track")


class YtmTerminalApp(App[None]):
    CSS = """
    Screen {
        background: #000000;
        color: #ECEFF1;
        layout: vertical;
        padding: 0 1;
    }
    #header {
        height: 1;
        background: #000000;
        color: #00FF66;
        padding: 0 1;
        margin-top: 1;
    }
    #search-bar {
        height: 3;
        background: #0A0D0E;
        border: round #1E2428;
        padding: 0 1;
    }
    #search-input {
        background: #0A0D0E;
        color: #ECEFF1;
        border: none;
    }
    #search-input:focus {
        border: none;
    }
    #tabs {
        height: 1;
        background: #000000;
        color: #78828A;
        padding: 0 1;
        margin: 1 0 0 0;
    }
    #status {
        height: 1;
        background: #0A0D0E;
        color: #78828A;
        padding: 0 1;
    }
    #track-list {
        height: 1fr;
        background: #0A0D0E;
        border: round #1E2428;
    }
    ListItem {
        background: #0A0D0E;
        color: #ECEFF1;
        padding: 0 1;
    }
    ListItem:hover {
        background: #111618;
    }
    ListItem.--highlight {
        background: #0A2617;
        color: #00FF66;
    }
    ListItem.current-track {
        color: #00FF66;
        text-style: bold;
    }
    #footer-player {
        height: 5;
        background: #0A0D0E;
        border: round #1E2428;
        padding: 0 1;
    }
    #now-playing {
        color: #00FF66;
        text-style: bold;
    }
    #progress-line {
        color: #ECEFF1;
    }
    #controls-hint {
        color: #78828A;
    }
    """

    BINDINGS = [
        Binding("/", "focus_search", "Ara", show=False),
        Binding("escape", "unfocus_search", "Listeye Don", show=False),
        Binding("space", "toggle_play", "Oynat/Duraklat", show=False),
        Binding("n", "next_track", "Sonraki", show=False),
        Binding("p", "prev_track", "Onceki", show=False),
        Binding("f", "toggle_favorite", "Favori", show=False),
        Binding("a", "add_to_queue", "Kuyruga Ekle", show=False),
        Binding("r", "toggle_radio", "Oto Radyo", show=False),
        Binding("l", "toggle_low_data", "Veri Tasarrufu", show=False),
        Binding("1", "tab_feed", "Oneri", show=False),
        Binding("2", "tab_search", "Ara", show=False),
        Binding("3", "tab_queue", "Kuyruk", show=False),
        Binding("4", "tab_saved", "Favori", show=False),
        Binding("q", "quit_app", "Cikis", show=False),
    ]

    def __init__(self) -> None:
        super().__init__()
        self.backend = YtmBackend()
        self.store = LocalStore()
        self.player = AudioPlayerProcess(on_complete=self._on_track_finished)

        self.active_tab: TabName = "feed"
        self.recommendations: list[Track] = []
        self.search_results: list[Track] = []
        self.queue: list[Track] = []
        self.favorites: list[Track] = []
        self.history: list[Track] = []
        self.current_index: int = -1

        self.auto_radio: bool = True
        self.low_data: bool = False
        self.status_msg: str = "ready"
        self._buffering: bool = False

    @property
    def current_track(self) -> Track | None:
        if 0 <= self.current_index < len(self.queue):
            return self.queue[self.current_index]
        return None

    def compose(self) -> ComposeResult:
        yield Static("", id="header", markup=False)
        with Horizontal(id="search-bar"):
            yield Input(
                placeholder="> ara: sarki, sanatci, youtube... (kisayol: /)",
                id="search-input",
            )
        yield Static("", id="tabs", markup=False)
        yield Static("# ready", id="status", markup=False)
        yield ListView(id="track-list")
        with Vertical(id="footer-player"):
            yield Static("[IDLE] sarki secilmedi", id="now-playing", markup=False)
            yield Static("[----------------------] 00:00/00:00", id="progress-line", markup=False)
            yield Static(
                "[Space:Oynat] [n:Sonraki] [p:Onceki] [f:Favori] [a:Kuyruk] [r:Radyo] [l:Kalite] [q:Cikis]",
                id="controls-hint",
                markup=False,
            )

    def on_mount(self) -> None:
        self._refresh_library()
        self._update_chrome()
        self.set_interval(0.5, self._update_progress)
        self._load_recommendations_async()

    def _refresh_library(self) -> None:
        self.favorites = self.store.get_favorites()
        self.history = self.store.get_recent_history()

    def _current_tracks(self) -> list[Track]:
        if self.active_tab == "feed":
            return self.recommendations
        if self.active_tab == "search":
            return self.search_results
        if self.active_tab == "queue":
            return self.queue
        return self.favorites if self.favorites else self.history

    def _update_chrome(self) -> None:
        q_label = "LOW DATA" if self.low_data else "HQ AUDIO"
        r_label = "RADIO ON" if self.auto_radio else "RADIO OFF"
        self.query_one("#header", Static).update(
            f"● YTM://TERM                         [{q_label}]  [{r_label}]"
        )
        tabs = [
            ("feed", "1:ONERI"),
            ("search", "2:ARA"),
            ("queue", f"3:KUYRUK({len(self.queue)})"),
            ("saved", f"4:FAVORI({len(self.favorites)})"),
        ]
        tab_str = "  ".join(
            f"[{label}]" if key == self.active_tab else f" {label} "
            for key, label in tabs
        )
        self.query_one("#tabs", Static).update(tab_str)
        self.query_one("#status", Static).update(f"# {self.status_msg}")

    def _rebuild_list(self) -> None:
        lv = self.query_one("#track-list", ListView)
        lv.clear()
        fav_ids = {t.video_id for t in self.favorites}
        cur_id = self.current_track.video_id if self.current_track else None
        for idx, track in enumerate(self._current_tracks()):
            lv.append(
                TrackRow(
                    track=track,
                    index=idx,
                    is_current=(track.video_id == cur_id),
                    is_fav=(track.video_id in fav_ids),
                )
            )
        self._update_chrome()

    def _update_progress(self) -> None:
        track = self.current_track
        np_widget = self.query_one("#now-playing", Static)
        pr_widget = self.query_one("#progress-line", Static)

        if not track:
            np_widget.update("[IDLE] sarki secilmedi")
            pr_widget.update("[----------------------] 00:00/00:00")
            return

        state = "[BUF]" if self._buffering else (
            "[PLAY]" if self.player.is_playing else "[PAUS]"
        )
        np_widget.update(f"{state} {track.artist} - {track.title}")

        pos = self.player.position_seconds
        dur = track.duration_seconds or 0
        ratio = min(1.0, pos / dur) if dur > 0 else 0.0
        blocks = 32
        filled = int(round(ratio * blocks))
        bar = "".join(
            "━" if i < filled else ("●" if i == filled and filled < blocks else "─")
            for i in range(blocks)
        )
        pr_widget.update(
            f"{Track.format_duration(pos)}  {bar}  {Track.format_duration(dur)}"
        )

    def _load_recommendations_async(self) -> None:
        self.status_msg = "oneriler yukleniyor..."
        self._update_chrome()
        seed = self.history[0].video_id if self.history else None

        def worker() -> None:
            recs = self.backend.get_recommendations(seed_video_id=seed)
            self.call_from_thread(self._on_recommendations_loaded, recs)

        threading.Thread(target=worker, daemon=True).start()

    def _on_recommendations_loaded(self, recs: list[Track]) -> None:
        self.recommendations = recs
        self.status_msg = (
            "oneriler hazir" if recs else "hazir — yukaridan arama yapin"
        )
        if self.active_tab == "feed":
            self._rebuild_list()
        else:
            self._update_chrome()

    def on_input_submitted(self, event: Input.Submitted) -> None:
        if event.input.id != "search-input":
            return
        query = event.value.strip()
        if not query:
            return
        self.active_tab = "search"
        self.status_msg = f'araniyor: "{query}"...'
        self._update_chrome()
        self.query_one("#track-list", ListView).focus()

        def worker() -> None:
            results = self.backend.search(query)
            self.call_from_thread(self._on_search_done, query, results)

        threading.Thread(target=worker, daemon=True).start()

    def _on_search_done(self, query: str, results: list[Track]) -> None:
        self.search_results = results
        self.status_msg = f'"{query}" icin {len(results)} sonuc'
        if self.active_tab == "search":
            self._rebuild_list()
        else:
            self._update_chrome()

    def on_list_view_selected(self, event: ListView.Selected) -> None:
        item = event.item
        if not isinstance(item, TrackRow):
            return
        tracks = self._current_tracks()
        if self.active_tab == "queue":
            self._play_track(item.track)
        else:
            self._play_track(item.track, from_list=tracks)

    def _play_track(self, track: Track, from_list: list[Track] | None = None) -> None:
        if from_list:
            self.queue = list(from_list)
            self.current_index = next(
                (i for i, t in enumerate(self.queue) if t.video_id == track.video_id),
                0,
            )
        else:
            idx = next(
                (i for i, t in enumerate(self.queue) if t.video_id == track.video_id),
                -1,
            )
            if idx >= 0:
                self.current_index = idx
            else:
                self.queue.append(track)
                self.current_index = len(self.queue) - 1

        self._start_current_index()

    def _start_current_index(self) -> None:
        track = self.current_track
        if not track:
            return
        self._buffering = True
        self.status_msg = f"ses akisi cozuluyor: {track.title}"
        self._rebuild_list()
        self._update_progress()

        low_data = self.low_data

        def worker() -> None:
            try:
                url = self.backend.resolve_audio_url(track.video_id, low_data=low_data)
                self.player.play_url(url)
                self.store.record_history(track)
                self.call_from_thread(self._on_playback_started, track)
            except Exception as exc:
                self.call_from_thread(self._on_playback_error, str(exc))

        threading.Thread(target=worker, daemon=True).start()

        if self.auto_radio and len(self.queue) - self.current_index <= 2:
            self._append_similar_async(track.video_id)

    def _on_playback_started(self, track: Track) -> None:
        self._buffering = False
        self.history = self.store.get_recent_history()
        self.status_msg = f"caliniyor: {track.title}"
        self._update_chrome()
        self._update_progress()

    def _on_playback_error(self, err: str) -> None:
        self._buffering = False
        self.status_msg = f"oynatma hatasi: {err}"
        self._update_chrome()
        self._update_progress()

    def _append_similar_async(self, video_id: str) -> None:
        def worker() -> None:
            similar = self.backend.get_similar(video_id)
            self.call_from_thread(self._merge_similar, similar)

        threading.Thread(target=worker, daemon=True).start()

    def _merge_similar(self, similar: list[Track]) -> None:
        existing = {t.video_id for t in self.queue}
        added = [t for t in similar if t.video_id not in existing][:10]
        if added:
            self.queue.extend(added)
            if self.active_tab == "queue":
                self._rebuild_list()
            else:
                self._update_chrome()

    def _on_track_finished(self) -> None:
        self.call_from_thread(self.action_next_track)

    def action_focus_search(self) -> None:
        self.query_one("#search-input", Input).focus()

    def action_unfocus_search(self) -> None:
        self.query_one("#track-list", ListView).focus()

    def action_toggle_play(self) -> None:
        if self.query_one("#search-input", Input).has_focus:
            return
        if self.current_track:
            self.player.toggle_pause()
            self._update_progress()

    def action_next_track(self) -> None:
        if not self.queue:
            return
        if self.current_index + 1 < len(self.queue):
            self.current_index += 1
            self._start_current_index()
        elif self.auto_radio and self.current_track:
            self._append_similar_async(self.current_track.video_id)

    def action_prev_track(self) -> None:
        if not self.queue:
            return
        if self.player.position_seconds > 4 and self.current_track:
            self.player.seek(0)
            return
        if self.current_index > 0:
            self.current_index -= 1
            self._start_current_index()

    def action_toggle_favorite(self) -> None:
        lv = self.query_one("#track-list", ListView)
        item = lv.highlighted_child
        track = item.track if isinstance(item, TrackRow) else self.current_track
        if not track:
            return
        added = self.store.toggle_favorite(track)
        self._refresh_library()
        self.status_msg = (
            f"favoriye eklendi: {track.title}"
            if added
            else f"favoriden cikarildi: {track.title}"
        )
        self._rebuild_list()

    def action_add_to_queue(self) -> None:
        lv = self.query_one("#track-list", ListView)
        item = lv.highlighted_child
        if not isinstance(item, TrackRow):
            return
        if all(t.video_id != item.track.video_id for t in self.queue):
            self.queue.append(item.track)
            self.status_msg = f"kuyruga eklendi: {item.track.title}"
            self._update_chrome()

    def action_toggle_radio(self) -> None:
        self.auto_radio = not self.auto_radio
        self.status_msg = f"auto-radio: {'ON' if self.auto_radio else 'OFF'}"
        self._update_chrome()

    def action_toggle_low_data(self) -> None:
        self.low_data = not self.low_data
        self.status_msg = (
            "kalite: LOW (veri/pil tasarrufu)" if self.low_data else "kalite: HIGH"
        )
        self._update_chrome()

    def action_tab_feed(self) -> None:
        self.active_tab = "feed"
        self._rebuild_list()

    def action_tab_search(self) -> None:
        self.active_tab = "search"
        self._rebuild_list()

    def action_tab_queue(self) -> None:
        self.active_tab = "queue"
        self._rebuild_list()

    def action_tab_saved(self) -> None:
        self.active_tab = "saved"
        self._rebuild_list()

    def action_quit_app(self) -> None:
        self.player.stop()
        self.exit()


if __name__ == "__main__":
    YtmTerminalApp().run()
