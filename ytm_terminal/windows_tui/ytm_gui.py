"""Clickable AMOLED terminal-styled desktop GUI for YouTube & YouTube Music."""

from __future__ import annotations

import json
import math
import shutil
import sys
import threading
import time
from pathlib import Path

from PyQt5.QtCore import QEvent, QObject, QSize, Qt, QTimer, pyqtSignal
from PyQt5.QtGui import QBrush, QColor, QFont, QPainter
from PyQt5.QtWidgets import (
    QApplication,
    QCheckBox,
    QDialog,
    QFileDialog,
    QFrame,
    QHBoxLayout,
    QInputDialog,
    QLabel,
    QLineEdit,
    QListWidget,
    QListWidgetItem,
    QMainWindow,
    QMenu,
    QMessageBox,
    QPlainTextEdit,
    QProgressBar,
    QPushButton,
    QSizePolicy,
    QSlider,
    QStackedWidget,
    QVBoxLayout,
    QWidget,
)

from ytm_backend import (
    APP_VERSION,
    AUDIO_CACHE_LIMIT_OPTIONS_MB,
    DEFAULT_GITHUB_REPO,
    DISCOVER_GENRES,
    PREF_AUDIO_CACHE_MAX_MB,
    PREF_AUTO_UPDATE_DOWNLOAD,
    PREF_AUTO_UPDATE_ENABLED,
    PREF_GITHUB_UPDATE_REPO,
    PREF_LOUDNESS_NORMALIZATION_ENABLED,
    PREF_REPEAT_MODE,
    PREF_SPONSORBLOCK_MODE,
    AudioCacheManager,
    AudioPlayerProcess,
    LanSyncServer,
    LocalStore,
    LyricLine,
    LyricsClient,
    LyricsResult,
    SponsorBlockClient,
    SponsorSegment,
    Track,
    YtmBackend,
    active_lyric_line_index,
    apply_staged_windows_update,
    check_latest_github_release,
    collect_artist_shuffle_tracks,
    connect_google_sync,
    disconnect_google_sync,
    download_and_apply_windows_update,
    download_and_verify_windows_update,
    extract_youtube_video_id,
    find_active_sponsor_segment,
    get_effective_update_repo,
    get_github_token,
    get_google_sync_status,
    get_local_lan_ip,
    has_github_token,
    loudness_db_to_volume_filter,
    next_repeat_mode,
    next_sponsorblock_mode,
    normalize_audio_cache_max_mb,
    normalize_repeat_mode,
    normalize_sponsorblock_mode,
    record_update_check,
    sanitize_error_message,
    should_auto_check_update,
    shuffle_tracks,
    shuffle_upcoming_queue,
    sponsor_category_label,
    sync_with_github_gist,
    sync_with_google,
    user_agent_for_stream_url,
)

_MAX_LOCAL_IMPORT_BYTES = 5 * 1024 * 1024


def _ask_plain_question(parent: QWidget, title: str, text: str) -> bool:
    box = QMessageBox(parent)
    box.setIcon(QMessageBox.Question)
    box.setWindowTitle(title)
    box.setTextFormat(Qt.PlainText)
    box.setText(text)
    box.setStandardButtons(QMessageBox.Yes | QMessageBox.No)
    box.setDefaultButton(QMessageBox.No)
    return box.exec_() == QMessageBox.Yes


def _show_plain_warning(parent: QWidget, title: str, text: str) -> None:
    box = QMessageBox(parent)
    box.setIcon(QMessageBox.Warning)
    box.setWindowTitle(title)
    box.setTextFormat(Qt.PlainText)
    box.setText(text)
    box.setStandardButtons(QMessageBox.Ok)
    box.exec_()

AMOLED_QSS = """
QMainWindow, QWidget {
    background-color: #000000;
    color: #ECEFF1;
    font-family: "Segoe UI", "Consolas", sans-serif;
    font-size: 13px;
}
QLineEdit {
    background-color: #0A0D0E;
    color: #ECEFF1;
    border: 1px solid #1E2428;
    border-radius: 8px;
    padding: 8px 12px;
    font-size: 13px;
}
QLineEdit:focus {
    border: 1px solid #00FF66;
}
QPushButton {
    background-color: #0A0D0E;
    color: #ECEFF1;
    border: 1px solid #1E2428;
    border-radius: 8px;
    padding: 6px 12px;
}
QPushButton:hover {
    border: 1px solid #00FF66;
    color: #00FF66;
}
QPushButton[active="true"] {
    background-color: #0A2617;
    color: #00FF66;
    border: 1px solid #00FF66;
    font-weight: bold;
}
QPushButton:disabled {
    background-color: #050708;
    color: #3E464C;
    border: 1px solid #121619;
}
QPushButton[shuffle="true"] {
    background-color: #0A2617;
    color: #00FF66;
    border: 1px solid #00FF66;
    font-weight: bold;
}
QPushButton[shuffle="true"]:hover {
    background-color: #103A23;
    color: #33FF85;
    border: 1px solid #33FF85;
}
QPushButton[shuffle="true"]:disabled {
    background-color: #050708;
    color: #3E464C;
    border: 1px solid #121619;
    font-weight: normal;
}
QPushButton#primaryBtn {
    background-color: #00FF66;
    color: #000000;
    border: none;
    font-family: "Consolas", monospace;
    font-weight: bold;
    font-size: 14px;
    border-radius: 17px;
    min-width: 36px;
    min-height: 34px;
    padding: 0px 10px;
}
QPushButton#primaryBtn:hover {
    background-color: #33FF85;
    color: #000000;
}
QPushButton#transportBtn {
    background-color: #0A0D0E;
    color: #ECEFF1;
    border: 1px solid #1E2428;
    border-radius: 8px;
    font-family: "Consolas", monospace;
    font-weight: bold;
    font-size: 13px;
    min-width: 34px;
    min-height: 34px;
    padding: 0px 8px;
}
QPushButton#transportBtn:hover {
    border: 1px solid #00FF66;
    color: #00FF66;
}
QPushButton#transportBtn[active="true"] {
    background-color: #0A2617;
    color: #00FF66;
    border: 1px solid #00FF66;
    font-weight: bold;
}
QListWidget {
    background-color: #000000;
    border: none;
    outline: none;
}
QListWidget::item {
    background-color: #0A0D0E;
    border: 1px solid #1E2428;
    border-radius: 8px;
    margin: 3px 0px;
    padding: 8px 12px;
}
QListWidget#trackList::item {
    background-color: #0A0D0E;
    border: 1px solid #1E2428;
    border-radius: 8px;
    margin: 3px 0px;
    padding: 0px;
}
QListWidget::item:selected, QListWidget#trackList::item:selected {
    background-color: #0A2617;
    border: 1px solid #00FF66;
}
QScrollBar:vertical {
    background: #000000;
    width: 8px;
    margin: 0px;
    border: none;
}
QScrollBar::handle:vertical {
    background: #1E2428;
    min-height: 28px;
    border-radius: 4px;
}
QScrollBar::handle:vertical:hover {
    background: #00FF66;
}
QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical {
    height: 0px;
    background: none;
    border: none;
}
QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical {
    background: none;
}
QScrollBar:horizontal {
    background: #000000;
    height: 8px;
    margin: 0px;
    border: none;
}
QScrollBar::handle:horizontal {
    background: #1E2428;
    min-width: 28px;
    border-radius: 4px;
}
QScrollBar::handle:horizontal:hover {
    background: #00FF66;
}
QScrollBar::add-line:horizontal, QScrollBar::sub-line:horizontal {
    width: 0px;
    background: none;
    border: none;
}
QScrollBar::add-page:horizontal, QScrollBar::sub-page:horizontal {
    background: none;
}
QSlider::groove:horizontal {
    height: 4px;
    background: #1E2428;
    border-radius: 2px;
}
QSlider::sub-page:horizontal {
    background: #00FF66;
    border-radius: 2px;
}
QSlider::handle:horizontal {
    background: #00FF66;
    width: 12px;
    height: 12px;
    margin: -4px 0;
    border-radius: 6px;
}
QMenu {
    background-color: #0A0D0E;
    color: #ECEFF1;
    border: 1px solid #1E2428;
}
QMenu::item:selected {
    background-color: #0A2617;
    color: #00FF66;
}
QPlainTextEdit {
    background-color: #0A0D0E;
    color: #ECEFF1;
    border: 1px solid #1E2428;
    border-radius: 8px;
    padding: 6px;
    font-family: "Consolas", monospace;
    font-size: 11.5px;
}
QProgressBar {
    background-color: #0A0D0E;
    color: #ECEFF1;
    border: 1px solid #1E2428;
    border-radius: 6px;
    text-align: center;
    height: 16px;
    font-family: "Consolas", monospace;
    font-size: 10.5px;
}
QProgressBar::chunk {
    background-color: #00FF66;
    border-radius: 5px;
}
"""


class ElidedLabel(QLabel):
    """Single-line label that truncates with an ellipsis instead of expanding horizontally."""

    def __init__(self, text: str = "", parent: QWidget | None = None) -> None:
        super().__init__(text, parent)
        self.setTextFormat(Qt.PlainText)
        self.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.setMinimumWidth(0)

    def paintEvent(self, event) -> None:
        painter = QPainter(self)
        elided = self.fontMetrics().elidedText(self.text(), Qt.ElideRight, self.width())
        painter.drawText(self.rect(), Qt.AlignLeft | Qt.AlignVCenter, elided)


class TrackItemWidget(QWidget):
    """Clean row that reveals Play/Favorite/Actions on mouse hover or right-click."""

    def __init__(
        self,
        index: int,
        track: Track,
        is_current: bool,
        is_fav: bool,
        on_fav,
        on_menu,
        remove_mode: bool = False,
        on_remove=None,
    ) -> None:
        super().__init__()
        self._index = index
        self._track = track
        self._is_current = is_current
        self._is_fav = is_fav
        self._on_menu = on_menu
        self.setAttribute(Qt.WA_Hover, True)
        self.setStyleSheet("background: transparent;")
        layout = QHBoxLayout(self)
        layout.setContentsMargins(10, 8, 8, 8)
        layout.setSpacing(8)

        self.idx_lbl = QLabel("▶" if is_current else f"{index + 1:02d}")
        self.idx_lbl.setFixedWidth(24)
        self.idx_lbl.setStyleSheet(
            f"font-family: Consolas; font-weight: bold; "
            f"color: {'#00FF66' if is_current else '#78828A'};"
        )
        layout.addWidget(self.idx_lbl)

        text_col = QVBoxLayout()
        text_col.setContentsMargins(0, 0, 0, 0)
        text_col.setSpacing(2)
        title_lbl = ElidedLabel(track.title)
        title_lbl.setStyleSheet(
            f"font-weight: 600; color: {'#00FF66' if is_current else '#ECEFF1'};"
        )
        sub_lbl = ElidedLabel(track.artist)
        sub_lbl.setStyleSheet("color: #78828A; font-size: 11.5px;")
        text_col.addWidget(title_lbl)
        text_col.addWidget(sub_lbl)
        layout.addLayout(text_col, 1)

        self.fav_dot = QLabel("★" if is_fav else "")
        self.fav_dot.setStyleSheet("color: #00FF66; font-size: 12px;")
        self.fav_dot.setVisible(is_fav)
        layout.addWidget(self.fav_dot)

        self.dur_lbl = QLabel(track.formatted_duration)
        self.dur_lbl.setStyleSheet(
            "font-family: Consolas; color: #78828A; font-size: 11px;"
        )
        layout.addWidget(self.dur_lbl)

        self.fav_btn = QPushButton("★" if is_fav else "☆")
        self.fav_btn.setFixedSize(28, 26)
        self.fav_btn.setToolTip("Favoriden çıkar" if is_fav else "Favoriye ekle")
        self.fav_btn.setStyleSheet(
            f"border: none; font-size: 14px; padding: 0px; "
            f"color: {'#00FF66' if is_fav else '#9BA7B4'};"
        )
        self.fav_btn.clicked.connect(lambda: on_fav(track))
        self.fav_btn.hide()
        layout.addWidget(self.fav_btn)

        if remove_mode and on_remove is not None:
            self.act_btn = QPushButton("✕")
            self.act_btn.setToolTip("Listeden çıkar")
            self.act_btn.setFixedSize(28, 26)
            self.act_btn.setStyleSheet("padding: 0px; color: #FF5C5C;")
            self.act_btn.clicked.connect(lambda: on_remove(track))
        else:
            self.act_btn = QPushButton("⋯")
            self.act_btn.setToolTip("Şarkı ve sanatçı işlemleri")
            self.act_btn.setFixedSize(28, 26)
            self.act_btn.setStyleSheet("padding: 0px;")
            self.act_btn.clicked.connect(lambda: on_menu(track, self.act_btn))
        self.act_btn.hide()
        layout.addWidget(self.act_btn)

    def enterEvent(self, event) -> None:
        self.fav_dot.hide()
        self.dur_lbl.hide()
        self.fav_btn.show()
        self.act_btn.show()
        if not self._is_current:
            self.idx_lbl.setText("▶")
            self.idx_lbl.setStyleSheet(
                "font-family: Consolas; font-weight: bold; color: #00FF66;"
            )
        self.setStyleSheet("background: #101619; border-radius: 7px;")
        super().enterEvent(event)

    def leaveEvent(self, event) -> None:
        self.fav_btn.hide()
        self.act_btn.hide()
        self.fav_dot.setVisible(self._is_fav)
        self.dur_lbl.show()
        if not self._is_current:
            self.idx_lbl.setText(f"{self._index + 1:02d}")
            self.idx_lbl.setStyleSheet(
                "font-family: Consolas; font-weight: bold; color: #78828A;"
            )
        self.setStyleSheet("background: transparent;")
        super().leaveEvent(event)

    def contextMenuEvent(self, event) -> None:
        self._on_menu(self._track, self)
        event.accept()

    def sizeHint(self) -> QSize:
        hint = super().sizeHint()
        return QSize(hint.width(), max(hint.height(), 52))


class _UpdateDialogSignals(QObject):
    check_done = pyqtSignal(dict)
    check_error = pyqtSignal(str)
    download_progress = pyqtSignal(int)
    download_done = pyqtSignal()
    download_error = pyqtSignal(str)


class _GoogleSyncDialogSignals(QObject):
    connected = pyqtSignal(object)
    synced = pyqtSignal(object)
    disconnected = pyqtSignal()
    error = pyqtSignal(str)


class _LyricsDialog(QDialog):
    """Pure AMOLED monospace synced lyrics dialog fetched on demand from LRCLIB."""

    loaded = pyqtSignal(object)
    failed = pyqtSignal(str)

    def __init__(
        self,
        parent: QWidget,
        track: Track | None,
        lyrics_client: LyricsClient,
        get_position_s,
        on_seek_s,
    ) -> None:
        super().__init__(parent)
        self._track = track
        self._client = lyrics_client
        self._get_position_s = get_position_s
        self._on_seek_s = on_seek_s
        self._synced_lines: list[LyricLine] = []
        self._active_index: int = -1
        self._active_font = QFont("Consolas", 11)
        self._active_font.setBold(True)
        self._normal_font = QFont("Consolas", 10)
        self._active_fg = QBrush(QColor("#00FF66"))
        self._active_bg = QBrush(QColor("#05120A"))
        self._normal_fg = QBrush(QColor("#78828A"))
        self._normal_bg = QBrush(QColor("#000000"))

        self.setWindowTitle("Sözler")
        self.resize(460, 560)
        self.setStyleSheet(
            "QDialog { background-color: #000000; color: #ECEFF1; }"
        )

        lay = QVBoxLayout(self)
        lay.setContentsMargins(14, 12, 14, 12)
        lay.setSpacing(8)

        self.lbl_title = QLabel(track.title if track else "Sözler")
        self.lbl_title.setTextFormat(Qt.PlainText)
        self.lbl_title.setWordWrap(True)
        self.lbl_title.setStyleSheet(
            "color: #00FF66; font-family: Consolas; font-size: 13.5px; font-weight: bold;"
        )
        lay.addWidget(self.lbl_title)

        self.lbl_artist = QLabel(track.artist if track else "")
        self.lbl_artist.setTextFormat(Qt.PlainText)
        self.lbl_artist.setStyleSheet(
            "color: #78828A; font-family: Consolas; font-size: 11px;"
        )
        if not track:
            self.lbl_artist.hide()
        lay.addWidget(self.lbl_artist)

        self.lbl_status = QLabel("Çalan bir şarkı yok." if not track else "Sözler yükleniyor...")
        self.lbl_status.setTextFormat(Qt.PlainText)
        self.lbl_status.setWordWrap(True)
        self.lbl_status.setAlignment(Qt.AlignCenter)
        self.lbl_status.setStyleSheet(
            "color: #78828A; font-family: Consolas; font-size: 11.5px; padding: 12px;"
        )
        lay.addWidget(self.lbl_status)

        self.synced_list = QListWidget()
        self.synced_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.synced_list.setWordWrap(True)
        self.synced_list.setStyleSheet(
            "QListWidget { background-color: #000000; border: 1px solid #1E2428; "
            "border-radius: 8px; padding: 6px; font-family: Consolas; }"
            "QListWidget::item { background-color: #000000; border: none; "
            "padding: 5px 8px; margin: 1px 0px; border-radius: 4px; }"
            "QListWidget::item:selected { background-color: #05120A; color: #00FF66; }"
        )
        self.synced_list.itemClicked.connect(self._on_item_clicked)
        self.synced_list.hide()
        lay.addWidget(self.synced_list, 1)

        self.plain_view = QPlainTextEdit()
        self.plain_view.setReadOnly(True)
        self.plain_view.setStyleSheet(
            "QPlainTextEdit { background-color: #000000; color: #ECEFF1; "
            "border: 1px solid #1E2428; border-radius: 8px; padding: 10px; "
            "font-family: Consolas; font-size: 11.5px; }"
        )
        self.plain_view.hide()
        lay.addWidget(self.plain_view, 1)

        btn_row = QHBoxLayout()
        self.lbl_mode = QLabel("")
        self.lbl_mode.setTextFormat(Qt.PlainText)
        self.lbl_mode.setStyleSheet(
            "color: #54606A; font-family: Consolas; font-size: 10px;"
        )
        btn_row.addWidget(self.lbl_mode)
        btn_row.addStretch()
        self.btn_close = QPushButton("Kapat")
        self.btn_close.clicked.connect(self.accept)
        btn_row.addWidget(self.btn_close)
        lay.addLayout(btn_row)

        self._sync_timer = QTimer(self)
        self._sync_timer.setInterval(300)
        self._sync_timer.timeout.connect(self._tick)

        self.loaded.connect(self._on_loaded)
        self.failed.connect(self._on_failed)

        if track is not None:
            self._start_fetch(track)

    def _start_fetch(self, track: Track) -> None:
        def worker() -> None:
            try:
                res = self._client.fetch_lyrics(
                    track.title,
                    track.artist,
                    duration_seconds=track.duration_seconds,
                )
                self.loaded.emit(res)
            except Exception as exc:
                self.failed.emit(sanitize_error_message(exc))

        threading.Thread(target=worker, daemon=True).start()

    def _on_loaded(self, res: LyricsResult) -> None:
        if not isinstance(res, LyricsResult):
            self.lbl_status.setText("Bu şarkı için söz bulunamadı.")
            self.lbl_status.show()
            return
        if res.has_synced:
            self._synced_lines = list(res.synced_lines)
            self._active_index = -1
            self.synced_list.clear()
            for line in self._synced_lines:
                item = QListWidgetItem(line.text)
                item.setData(Qt.UserRole, line.time_seconds)
                item.setFont(self._normal_font)
                item.setForeground(self._normal_fg)
                item.setBackground(self._normal_bg)
                self.synced_list.addItem(item)
            self.lbl_status.hide()
            self.plain_view.hide()
            self.synced_list.show()
            self.lbl_mode.setText("LRCLIB • Senkronize")
            self._tick()
            self._sync_timer.start()
        elif res.plain_lyrics:
            self.lbl_status.hide()
            self.synced_list.hide()
            self.plain_view.setPlainText(res.plain_lyrics)
            self.plain_view.show()
            self.lbl_mode.setText("LRCLIB • Düz metin")
        elif res.instrumental:
            self.synced_list.hide()
            self.plain_view.hide()
            self.lbl_status.setText("Bu parça enstrümantal.")
            self.lbl_status.show()
            self.lbl_mode.setText("LRCLIB")
        else:
            self.synced_list.hide()
            self.plain_view.hide()
            self.lbl_status.setText("Bu şarkı için söz bulunamadı.")
            self.lbl_status.show()
            self.lbl_mode.setText("LRCLIB")

    def _on_failed(self, err: str) -> None:
        self.synced_list.hide()
        self.plain_view.hide()
        self.lbl_status.setText(f"Sözler alınamadı: {sanitize_error_message(err)}")
        self.lbl_status.show()

    def _on_item_clicked(self, item: QListWidgetItem) -> None:
        ts = item.data(Qt.UserRole)
        if isinstance(ts, (int, float)) and math.isfinite(ts):
            self._on_seek_s(float(ts))
            self.update_position(float(ts))

    def _tick(self) -> None:
        if not self._synced_lines:
            return
        self.update_position(float(self._get_position_s()))

    def update_position(self, position_s: float) -> None:
        if not self._synced_lines:
            return
        idx = active_lyric_line_index(self._synced_lines, position_s)
        if idx == self._active_index:
            return
        if 0 <= self._active_index < self.synced_list.count():
            old_item = self.synced_list.item(self._active_index)
            if old_item is not None:
                old_item.setFont(self._normal_font)
                old_item.setForeground(self._normal_fg)
                old_item.setBackground(self._normal_bg)
        self._active_index = idx
        if 0 <= idx < self.synced_list.count():
            new_item = self.synced_list.item(idx)
            if new_item is not None:
                new_item.setFont(self._active_font)
                new_item.setForeground(self._active_fg)
                new_item.setBackground(self._active_bg)
                self.synced_list.scrollToItem(
                    new_item, self.synced_list.PositionAtCenter
                )

    def done(self, result: int) -> None:
        self._sync_timer.stop()
        super().done(result)

    def closeEvent(self, event) -> None:
        self._sync_timer.stop()
        super().closeEvent(event)


class YtmDesktopApp(QMainWindow):
    recs_loaded = pyqtSignal(list)
    discover_loaded = pyqtSignal(dict)
    search_done = pyqtSignal(list, list, str)
    playback_started = pyqtSignal(object, int)
    playback_error = pyqtSignal(str, int)
    similar_loaded = pyqtSignal(list)
    track_finished = pyqtSignal()
    artist_latest_loaded = pyqtSignal(list)
    artist_search_done = pyqtSignal(list)
    artist_detail_loaded = pyqtSignal(str, dict)
    artist_follow_done = pyqtSignal()
    link_metadata_loaded = pyqtSignal(object)
    sync_received = pyqtSignal()
    auto_update_found = pyqtSignal(dict)
    auto_update_progress = pyqtSignal(int, str)
    auto_update_ready = pyqtSignal(str, object, object, str)
    auto_update_error = pyqtSignal(str)
    sb_segments_loaded = pyqtSignal(str, list)
    cache_download_done = pyqtSignal(str, bool, str)

    def __init__(
        self,
        *,
        store: LocalStore | None = None,
        audio_cache: AudioCacheManager | None = None,
        sponsorblock: SponsorBlockClient | None = None,
        lyrics_client: LyricsClient | None = None,
        auto_load: bool = True,
    ) -> None:
        super().__init__()
        self.setWindowTitle(f"YTM://PLAY — v{APP_VERSION}")
        self.resize(540, 760)

        self.backend = YtmBackend()
        self.store = store if store is not None else LocalStore()
        cache_limit_mb = normalize_audio_cache_max_mb(
            self.store.get_pref(PREF_AUDIO_CACHE_MAX_MB)
        )
        self.audio_cache = (
            audio_cache
            if audio_cache is not None
            else AudioCacheManager(
                cache_dir=self.store.db_path.parent / "audio_cache",
                max_mb=cache_limit_mb,
            )
        )
        self.sponsorblock = (
            sponsorblock if sponsorblock is not None else SponsorBlockClient()
        )
        self.lyrics_client = (
            lyrics_client if lyrics_client is not None else LyricsClient()
        )
        self.player = AudioPlayerProcess(
            on_complete=lambda: self.track_finished.emit(),
            cache_dir=self.audio_cache.cache_dir,
        )

        self.recommendations: list[Track] = []
        self.discover_new_tracks: list[Track] = []
        self.discover_trending_tracks: list[Track] = []
        self.discover_artists: list[tuple[str, str, str]] = []
        self.active_discover_genre: str = "Tümü"
        self.search_results: list[Track] = []
        self.search_artists_results: list[tuple[str, str]] = []
        self.queue: list[Track] = []
        self.current_index: int = -1
        self.showing_search: bool = False
        self.auto_radio: bool = True
        self.low_data: bool = False
        self.loudness_normalization: bool = self.store.get_bool_pref(
            PREF_LOUDNESS_NORMALIZATION_ENABLED, default=True
        )
        self.repeat_mode: str = normalize_repeat_mode(
            self.store.get_pref(PREF_REPEAT_MODE)
        )
        self.sponsorblock_mode: str = normalize_sponsorblock_mode(
            self.store.get_pref(PREF_SPONSORBLOCK_MODE)
        )
        self._sb_video_id: str | None = None
        self._sb_segments: list[SponsorSegment] = []
        self._sb_handled_uuids: set[str] = set()
        self._sb_active_segment: SponsorSegment | None = None
        self._sb_notice_gen: int = 0
        self._sb_showing_notice: bool = False
        self._playing_from_cache: bool = False
        self._cache_downloading_ids: set[str] = set()
        self._sleep_deadline_mono: float | None = None
        self._sleep_end_of_track: bool = False
        self._sleep_last_label: str = ""
        self.active_playlist_id: int | None = None
        self.showing_favorites: bool = False
        self.playlist_tracks: list[Track] = []
        self.followed_latest_tracks: list[Track] = []
        self.artist_search_results: list[tuple[str, str]] = []
        self.selected_artist: tuple[str, str] | None = None
        self.selected_artist_profile: dict[str, list[Track]] = {
            "latest": [],
            "popular": [],
            "all": [],
        }
        self.artist_profile_tab: str = "latest"
        self.profile_return_tab: int = 1
        self.selected_artist_tracks: list[Track] = []
        self.show_latest_artists_view: bool = True
        self._buffering: bool = False
        self._play_generation: int = 0
        self._similar_fetching: bool = False
        self._pending_update_info: dict | None = None
        self._staged_update: tuple[str, Path, Path, str] | None = None
        self._update_downloading: bool = False
        self._update_applying: bool = False
        self._update_dismissed_tag: str | None = None

        self.sync_server = LanSyncServer(
            store=self.store,
            on_synced=lambda: self.sync_received.emit(),
        )

        self._build_ui()
        self._connect_signals()

        self._timer = QTimer(self)
        self._timer.setInterval(500)
        self._timer.timeout.connect(self._update_progress)

        self._sleep_timer = QTimer(self)
        self._sleep_timer.setInterval(1000)
        self._sleep_timer.timeout.connect(self._on_sleep_tick)

        self._update_loudness_button()
        self._update_repeat_button()
        self._update_sleep_button()
        self._update_sb_button()
        self._update_cache_button()

        if auto_load:
            self._load_discover_feed("Tümü")
            self._check_local_backup_restore()
            QTimer.singleShot(1500, self._maybe_auto_check_update)

    @property
    def current_track(self) -> Track | None:
        if 0 <= self.current_index < len(self.queue):
            return self.queue[self.current_index]
        return None

    def _build_ui(self) -> None:
        root = QWidget()
        self.setCentralWidget(root)
        main = QVBoxLayout(root)
        main.setContentsMargins(12, 10, 12, 10)
        main.setSpacing(8)

        # Top Bar
        top = QHBoxLayout()
        top.setSpacing(5)
        brand = QLabel("● YTM://PLAY")
        brand.setStyleSheet(
            "font-family: Consolas; font-weight: bold; color: #00FF66; font-size: 13px;"
        )
        top.addWidget(brand)
        top.addStretch()

        top_btn_style = "padding: 3px 6px; font-size: 10px;"
        self.btn_quality = QPushButton("YÜKSEK SES")
        self.btn_quality.setStyleSheet(top_btn_style)
        self.btn_quality.clicked.connect(self._toggle_quality)
        self.btn_loudness = QPushButton("DENGE: ON")
        self.btn_loudness.setStyleSheet(top_btn_style)
        self.btn_loudness.setToolTip("Otomatik ses seviyesi dengeleme (loudnessDb)")
        self.btn_loudness.clicked.connect(self._toggle_loudness_normalization)
        self.btn_radio = QPushButton("RADYO: ON")
        self.btn_radio.setStyleSheet(top_btn_style)
        self.btn_radio.setProperty("active", "true")
        self.btn_radio.clicked.connect(self._toggle_radio)
        self.btn_sb = QPushButton("SB: SOR")
        self.btn_sb.setStyleSheet(top_btn_style)
        self.btn_sb.setToolTip("SponsorBlock: Sor / Otomatik Atla / Kapalı")
        self.btn_sb.clicked.connect(self._cycle_sponsorblock_mode)
        self.btn_sync = QPushButton("SYNC")
        self.btn_sync.setStyleSheet(top_btn_style)
        self.btn_sync.clicked.connect(self._show_sync_dialog)
        self.btn_update = QPushButton("Güncelle")
        self.btn_update.setStyleSheet(top_btn_style)
        self.btn_update.clicked.connect(self._show_update_dialog)
        top.addWidget(self.btn_quality)
        top.addWidget(self.btn_loudness)
        top.addWidget(self.btn_radio)
        top.addWidget(self.btn_sb)
        top.addWidget(self.btn_sync)
        top.addWidget(self.btn_update)
        main.addLayout(top)

        # Non-blocking AMOLED auto-update banner (hidden until verified update exists)
        self.update_bar = QFrame()
        self.update_bar.setStyleSheet(
            "QFrame { background-color: #05120A; border: 1px solid #00FF66; border-radius: 8px; }"
        )
        ub_lay = QHBoxLayout(self.update_bar)
        ub_lay.setContentsMargins(10, 6, 8, 6)
        ub_lay.setSpacing(6)
        self.lbl_update_bar = QLabel("")
        self.lbl_update_bar.setTextFormat(Qt.PlainText)
        self.lbl_update_bar.setStyleSheet(
            "border: none; color: #00FF66; font-family: Consolas; font-weight: bold; font-size: 11.5px;"
        )
        self.lbl_update_bar.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Preferred)
        self.btn_update_bar_action = QPushButton("İndir & Güncelle")
        self.btn_update_bar_action.setProperty("active", "true")
        self.btn_update_bar_action.setStyleSheet("padding: 4px 10px; font-size: 11px;")
        self.btn_update_bar_action.clicked.connect(self._on_update_bar_action)
        self.btn_update_bar_later = QPushButton("Sonra")
        self.btn_update_bar_later.setStyleSheet("padding: 4px 8px; font-size: 11px;")
        self.btn_update_bar_later.clicked.connect(self._dismiss_update_bar)
        ub_lay.addWidget(self.lbl_update_bar, 1)
        ub_lay.addWidget(self.btn_update_bar_action)
        ub_lay.addWidget(self.btn_update_bar_later)
        self.update_bar.hide()
        main.addWidget(self.update_bar)

        # Non-blocking AMOLED local backup restore banner (shown only if library is empty and backup exists)
        self.backup_bar = QFrame()
        self.backup_bar.setStyleSheet(
            "QFrame { background-color: #05120A; border: 1px solid #00FF66; border-radius: 8px; }"
        )
        bb_lay = QHBoxLayout(self.backup_bar)
        bb_lay.setContentsMargins(10, 6, 8, 6)
        bb_lay.setSpacing(6)
        self.lbl_backup_bar = QLabel(
            "Önceki yedeğiniz bulundu — sanatçılar, favoriler ve listeler"
        )
        self.lbl_backup_bar.setTextFormat(Qt.PlainText)
        self.lbl_backup_bar.setStyleSheet(
            "border: none; color: #00FF66; font-family: Consolas; font-weight: bold; font-size: 11.5px;"
        )
        self.lbl_backup_bar.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Preferred)
        self.btn_backup_restore = QPushButton("Yedeği Geri Yükle")
        self.btn_backup_restore.setProperty("active", "true")
        self.btn_backup_restore.setStyleSheet("padding: 4px 10px; font-size: 11px;")
        self.btn_backup_restore.clicked.connect(self._restore_backup_from_banner)
        self.btn_backup_dismiss = QPushButton("Kapat")
        self.btn_backup_dismiss.setStyleSheet("padding: 4px 8px; font-size: 11px;")
        self.btn_backup_dismiss.clicked.connect(self.backup_bar.hide)
        bb_lay.addWidget(self.lbl_backup_bar, 1)
        bb_lay.addWidget(self.btn_backup_restore)
        bb_lay.addWidget(self.btn_backup_dismiss)
        self.backup_bar.hide()
        main.addWidget(self.backup_bar)

        # Navigation Tabs
        nav = QHBoxLayout()
        self.tab_btns: list[QPushButton] = []
        for idx, label in enumerate(
            ("Keşfet && Ara", "Sanatçılar", "Listeler", "Sıra (0)")
        ):
            b = QPushButton(label)
            b.setProperty("active", "true" if idx == 0 else "false")
            b.clicked.connect(lambda _, i=idx: self._switch_tab(i))
            nav.addWidget(b)
            self.tab_btns.append(b)
        main.addLayout(nav)

        # Stacked Views
        self.stack = QStackedWidget()
        self.stack.addWidget(self._build_discover_page())
        self.stack.addWidget(self._build_artists_page())
        self.stack.addWidget(self._build_playlists_page())
        self.stack.addWidget(self._build_queue_page())
        main.addWidget(self.stack, 1)

        # Non-blocking SponsorBlock bar (hidden unless active segment or brief auto-skip notice)
        self.sb_bar = QFrame()
        self.sb_bar.setStyleSheet(
            "QFrame { background-color: #05120A; border: 1px solid #00FF66; border-radius: 8px; }"
        )
        sb_lay = QHBoxLayout(self.sb_bar)
        sb_lay.setContentsMargins(10, 5, 8, 5)
        sb_lay.setSpacing(6)
        self.lbl_sb_bar = QLabel("")
        self.lbl_sb_bar.setTextFormat(Qt.PlainText)
        self.lbl_sb_bar.setStyleSheet(
            "border: none; color: #00FF66; font-family: Consolas; font-weight: bold; font-size: 11px;"
        )
        self.lbl_sb_bar.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Preferred)
        self.btn_sb_skip = QPushButton("Atla")
        self.btn_sb_skip.setProperty("active", "true")
        self.btn_sb_skip.setStyleSheet("padding: 3px 10px; font-size: 11px;")
        self.btn_sb_skip.clicked.connect(self._skip_active_sponsor_segment)
        self.btn_sb_dismiss = QPushButton("✕")
        self.btn_sb_dismiss.setStyleSheet("padding: 3px 7px; font-size: 11px;")
        self.btn_sb_dismiss.clicked.connect(self._dismiss_active_sponsor_segment)
        sb_lay.addWidget(self.lbl_sb_bar, 1)
        sb_lay.addWidget(self.btn_sb_skip)
        sb_lay.addWidget(self.btn_sb_dismiss)
        self.sb_bar.hide()
        main.addWidget(self.sb_bar)

        # Mini-Player Dock
        dock = QFrame()
        dock.setStyleSheet(
            "QFrame { background-color: #0A0D0E; border: 1px solid #1E2428; border-radius: 12px; }"
        )
        dock_l = QVBoxLayout(dock)
        dock_l.setContentsMargins(12, 10, 12, 8)
        dock_l.setSpacing(6)

        row1 = QHBoxLayout()
        info_col = QVBoxLayout()
        info_col.setSpacing(1)
        self.lbl_title = ElidedLabel("Şarkı seçilmedi")
        self.lbl_title.setStyleSheet(
            "border: none; color: #00FF66; font-weight: bold; font-size: 13.5px;"
        )
        artist_row = QHBoxLayout()
        artist_row.setContentsMargins(0, 0, 0, 0)
        artist_row.setSpacing(6)
        self.lbl_artist = ElidedLabel("Keşfet'ten bir şarkıya tıklayın")
        self.lbl_artist.setStyleSheet("border: none; color: #78828A; font-size: 11.5px;")
        self.lbl_audio_quality = QLabel("")
        self.lbl_audio_quality.setTextFormat(Qt.PlainText)
        self.lbl_audio_quality.setStyleSheet(
            "border: 1px solid #0E3A20; background-color: #05120A; "
            "color: #00FF66; font-family: Consolas; font-size: 9.5px; "
            "font-weight: bold; border-radius: 4px; padding: 1px 5px;"
        )
        self.lbl_audio_quality.hide()
        artist_row.addWidget(self.lbl_artist, 1)
        artist_row.addWidget(self.lbl_audio_quality, 0)
        info_col.addWidget(self.lbl_title)
        info_col.addLayout(artist_row)
        row1.addLayout(info_col, 1)

        btn_prev = QPushButton("|<")
        btn_prev.setObjectName("transportBtn")
        btn_prev.clicked.connect(self._prev_track)
        self.btn_play = QPushButton("▶")
        self.btn_play.setObjectName("primaryBtn")
        self.btn_play.clicked.connect(self._toggle_play)
        btn_next = QPushButton(">|")
        btn_next.setObjectName("transportBtn")
        btn_next.clicked.connect(self._next_track)
        self.btn_dock_shuffle = QPushButton("⇄")
        self.btn_dock_shuffle.setObjectName("transportBtn")
        self.btn_dock_shuffle.setProperty("shuffle", "true")
        self.btn_dock_shuffle.setToolTip("Sıradaki şarkıları karıştır")
        self.btn_dock_shuffle.setEnabled(False)
        self.btn_dock_shuffle.clicked.connect(self._shuffle_queue)
        self.btn_dock_repeat = QPushButton("↻")
        self.btn_dock_repeat.setObjectName("transportBtn")
        self.btn_dock_repeat.setToolTip("Tekrar: Kapalı (tıkla: Liste → Tek)")
        self.btn_dock_repeat.clicked.connect(self._cycle_repeat_mode)
        self.btn_dock_sleep = QPushButton("⏱")
        self.btn_dock_sleep.setObjectName("transportBtn")
        self.btn_dock_sleep.setToolTip("Uyku zamanlayıcısı")
        self.btn_dock_sleep.clicked.connect(self._show_sleep_menu)
        row1.setSpacing(4)
        row1.addWidget(btn_prev)
        row1.addWidget(self.btn_play)
        row1.addWidget(btn_next)
        row1.addWidget(self.btn_dock_shuffle)
        row1.addWidget(self.btn_dock_repeat)
        row1.addWidget(self.btn_dock_sleep)
        dock_l.addLayout(row1)

        seek_row = QHBoxLayout()
        self.lbl_pos = QLabel("00:00")
        self.lbl_pos.setStyleSheet("border: none; font-family: Consolas; color: #78828A; font-size: 11px;")
        self.slider = QSlider(Qt.Horizontal)
        self.slider.setRange(0, 1000)
        self.slider.sliderReleased.connect(self._on_seek)
        self.lbl_dur = QLabel("00:00")
        self.lbl_dur.setStyleSheet("border: none; font-family: Consolas; color: #78828A; font-size: 11px;")
        seek_row.addWidget(self.lbl_pos)
        seek_row.addWidget(self.slider, 1)
        seek_row.addWidget(self.lbl_dur)
        dock_l.addLayout(seek_row)

        tools_row = QHBoxLayout()
        tools_row.setContentsMargins(0, 0, 0, 0)
        tools_row.setSpacing(6)
        self.lbl_cache_status = QLabel("")
        self.lbl_cache_status.setTextFormat(Qt.PlainText)
        self.lbl_cache_status.setStyleSheet(
            "border: none; color: #00FF66; font-family: Consolas; font-size: 10.5px;"
        )
        self.lbl_cache_status.hide()
        tools_row.addWidget(self.lbl_cache_status)
        tools_row.addStretch()

        tool_btn_style = "padding: 2px 8px; font-size: 10.5px; font-family: Consolas;"
        self.btn_dock_cache = QPushButton("↓")
        self.btn_dock_cache.setStyleSheet(tool_btn_style)
        self.btn_dock_cache.setToolTip("Çevrimdışı önbelleğe indir")
        self.btn_dock_cache.clicked.connect(self._on_dock_cache_clicked)
        self.btn_cache_mgr = QPushButton("Önbellek")
        self.btn_cache_mgr.setStyleSheet(tool_btn_style)
        self.btn_cache_mgr.setToolTip("Çevrimdışı önbellek boyutu ve limiti")
        self.btn_cache_mgr.clicked.connect(self._show_cache_dialog)
        self.btn_lyrics = QPushButton("Sözler")
        self.btn_lyrics.setStyleSheet(tool_btn_style)
        self.btn_lyrics.setToolTip("LRCLIB senkronize şarkı sözleri (isteğe bağlı)")
        self.btn_lyrics.clicked.connect(self._show_lyrics_dialog)
        tools_row.addWidget(self.btn_dock_cache)
        tools_row.addWidget(self.btn_cache_mgr)
        tools_row.addWidget(self.btn_lyrics)
        dock_l.addLayout(tools_row)

        main.addWidget(dock)

    def _build_discover_page(self) -> QWidget:
        w = QWidget()
        l = QVBoxLayout(w)
        l.setContentsMargins(0, 0, 0, 0)
        l.setSpacing(6)

        search_row = QHBoxLayout()
        self.search_input = QLineEdit()
        self.search_input.setPlaceholderText("Şarkı, sanatçı veya YouTube linki yapıştır...")
        self.search_input.returnPressed.connect(self._run_search)
        btn_clear = QPushButton("Temizle")
        btn_clear.clicked.connect(self._clear_search)
        search_row.addWidget(self.search_input, 1)
        search_row.addWidget(btn_clear)
        l.addLayout(search_row)

        self.discover_genres_row = QHBoxLayout()
        self.discover_genres_row.setContentsMargins(0, 0, 0, 0)
        self.discover_genres_row.setSpacing(4)
        self.genre_btns: dict[str, QPushButton] = {}
        for g in DISCOVER_GENRES[:6]:
            gb = QPushButton(g)
            gb.setProperty("active", "true" if g == "Tümü" else "false")
            gb.setStyleSheet("padding: 4px 8px; font-size: 11px;")
            gb.clicked.connect(lambda _, genre=g: self._load_discover_feed(genre))
            self.genre_btns[g] = gb
            self.discover_genres_row.addWidget(gb)
        self.discover_genres_row.addStretch()
        l.addLayout(self.discover_genres_row)

        self.discover_artists_box = QWidget()
        dab_l = QVBoxLayout(self.discover_artists_box)
        dab_l.setContentsMargins(0, 0, 0, 0)
        dab_l.setSpacing(4)
        self.lbl_discover_artists = QLabel("POPÜLER & YENİ SANATÇILAR")
        self.lbl_discover_artists.setStyleSheet(
            "font-family: Consolas; color: #00FF66; font-size: 11px; font-weight: bold;"
        )
        dab_l.addWidget(self.lbl_discover_artists)
        self.discover_artists_row = QHBoxLayout()
        self.discover_artists_row.setContentsMargins(0, 0, 0, 0)
        self.discover_artists_row.setSpacing(6)
        dab_l.addLayout(self.discover_artists_row)
        self.discover_artists_box.hide()
        l.addWidget(self.discover_artists_box)

        hdr = QHBoxLayout()
        hdr.setSpacing(5)
        self.lbl_feed_title = ElidedLabel("KEŞFET • YENİ ÇIKANLAR & TRENDLER")
        self.lbl_feed_title.setStyleSheet(
            "font-family: Consolas; color: #78828A; font-size: 11.5px; font-weight: bold;"
        )
        self.btn_discover_new_shuffle = QPushButton("Yeni ⇄")
        self.btn_discover_new_shuffle.setProperty("shuffle", "true")
        self.btn_discover_new_shuffle.setToolTip("Yeni çıkan şarkıları karıştırarak çal")
        self.btn_discover_new_shuffle.setStyleSheet("padding: 4px 8px; font-size: 11px;")
        self.btn_discover_new_shuffle.setEnabled(False)
        self.btn_discover_new_shuffle.clicked.connect(lambda: self._shuffle_discover("new"))

        self.btn_discover_trend_shuffle = QPushButton("Trend ⇄")
        self.btn_discover_trend_shuffle.setProperty("shuffle", "true")
        self.btn_discover_trend_shuffle.setToolTip("Trend şarkıları karıştırarak çal")
        self.btn_discover_trend_shuffle.setStyleSheet("padding: 4px 8px; font-size: 11px;")
        self.btn_discover_trend_shuffle.setEnabled(False)
        self.btn_discover_trend_shuffle.clicked.connect(lambda: self._shuffle_discover("trend"))

        self.btn_discover_shuffle = QPushButton("⇄ Karıştır")
        self.btn_discover_shuffle.setProperty("shuffle", "true")
        self.btn_discover_shuffle.setToolTip("Keşfet şarkılarını karıştırarak çal")
        self.btn_discover_shuffle.setStyleSheet("padding: 4px 9px; font-size: 11px;")
        self.btn_discover_shuffle.setEnabled(False)
        self.btn_discover_shuffle.clicked.connect(lambda: self._shuffle_discover("combined"))

        self.btn_search_shuffle = QPushButton("⇄ Karıştır")
        self.btn_search_shuffle.setProperty("shuffle", "true")
        self.btn_search_shuffle.setToolTip("Arama sonuçlarını karıştırarak çal")
        self.btn_search_shuffle.setStyleSheet("padding: 4px 9px; font-size: 11px;")
        self.btn_search_shuffle.setEnabled(False)
        self.btn_search_shuffle.clicked.connect(self._shuffle_search)
        self.btn_search_shuffle.hide()

        self.btn_discover_refresh = QPushButton("Yenile")
        self.btn_discover_refresh.setStyleSheet("padding: 4px 9px; font-size: 11px;")
        self.btn_discover_refresh.clicked.connect(
            lambda: self._load_discover_feed(self.active_discover_genre)
        )
        hdr.addWidget(self.lbl_feed_title, 1)
        hdr.addWidget(self.btn_discover_new_shuffle)
        hdr.addWidget(self.btn_discover_trend_shuffle)
        hdr.addWidget(self.btn_discover_shuffle)
        hdr.addWidget(self.btn_search_shuffle)
        hdr.addWidget(self.btn_discover_refresh)
        l.addLayout(hdr)

        self.lbl_discover_status = ElidedLabel("")
        self.lbl_discover_status.setStyleSheet(
            "color: #00FF66; font-family: Consolas; font-size: 11px;"
        )
        self.lbl_discover_status.hide()
        l.addWidget(self.lbl_discover_status)

        self.discover_list = QListWidget()
        self.discover_list.setObjectName("trackList")
        self.discover_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.discover_list.itemClicked.connect(self._on_discover_clicked)
        l.addWidget(self.discover_list, 1)
        return w

    def _build_artists_page(self) -> QWidget:
        self.art_stack = QStackedWidget()

        # Page 0: Latest Releases / Followed Artists
        main_w = QWidget()
        ml = QVBoxLayout(main_w)
        ml.setContentsMargins(0, 0, 0, 0)
        ml.setSpacing(6)

        sub_nav = QHBoxLayout()
        self.btn_art_latest = QPushButton("Son")
        self.btn_art_latest.setProperty("active", "true")
        self.btn_art_latest.clicked.connect(lambda: self._switch_artist_sub(0))
        self.btn_art_followed = QPushButton("Takip (0)")
        self.btn_art_followed.setProperty("active", "false")
        self.btn_art_followed.clicked.connect(lambda: self._switch_artist_sub(1))
        self.btn_art_blocked = QPushButton("Engelli (0)")
        self.btn_art_blocked.setProperty("active", "false")
        self.btn_art_blocked.clicked.connect(lambda: self._switch_artist_sub(2))
        btn_art_refresh = QPushButton("Yenile")
        btn_art_refresh.clicked.connect(self._load_followed_latest)
        sub_nav.addWidget(self.btn_art_latest, 1)
        sub_nav.addWidget(self.btn_art_followed, 1)
        sub_nav.addWidget(self.btn_art_blocked, 1)
        sub_nav.addWidget(btn_art_refresh)
        ml.addLayout(sub_nav)

        self.art_sub_stack = QStackedWidget()

        # Sub 0: Latest tracks from followed artists
        latest_w = QWidget()
        ll = QVBoxLayout(latest_w)
        ll.setContentsMargins(0, 0, 0, 0)
        ll.setSpacing(6)
        lat_hdr = QHBoxLayout()
        self.lbl_art_status = ElidedLabel("Takip ettiğiniz sanatçıların en son şarkıları")
        self.lbl_art_status.setStyleSheet("color: #78828A; font-size: 11.5px;")
        self.btn_followed_latest_shuffle = QPushButton("⇄ Karıştır")
        self.btn_followed_latest_shuffle.setProperty("shuffle", "true")
        self.btn_followed_latest_shuffle.setToolTip(
            "Takip edilen sanatçıların son şarkılarını karıştırarak çal"
        )
        self.btn_followed_latest_shuffle.setStyleSheet("padding: 4px 10px; font-size: 11px;")
        self.btn_followed_latest_shuffle.setEnabled(False)
        self.btn_followed_latest_shuffle.clicked.connect(self._shuffle_followed_latest)
        lat_hdr.addWidget(self.lbl_art_status, 1)
        lat_hdr.addWidget(self.btn_followed_latest_shuffle)
        ll.addLayout(lat_hdr)
        self.art_latest_list = QListWidget()
        self.art_latest_list.setObjectName("trackList")
        self.art_latest_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.art_latest_list.itemClicked.connect(self._on_art_latest_clicked)
        ll.addWidget(self.art_latest_list, 1)
        self.art_sub_stack.addWidget(latest_w)

        # Sub 1: Followed artists + search
        fol_w = QWidget()
        fl = QVBoxLayout(fol_w)
        fl.setContentsMargins(0, 0, 0, 0)
        fl.setSpacing(6)

        as_row = QHBoxLayout()
        self.art_search_input = QLineEdit()
        self.art_search_input.setPlaceholderText("Sanatçı ara ve takip et...")
        self.art_search_input.returnPressed.connect(self._run_artist_search)
        btn_as_clear = QPushButton("Temizle")
        btn_as_clear.clicked.connect(self._clear_artist_search)
        as_row.addWidget(self.art_search_input, 1)
        as_row.addWidget(btn_as_clear)
        fl.addLayout(as_row)

        self.art_people_list = QListWidget()
        self.art_people_list.setObjectName("trackList")
        self.art_people_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.art_people_list.setContextMenuPolicy(Qt.CustomContextMenu)
        self.art_people_list.customContextMenuRequested.connect(
            self._on_artist_list_context_menu
        )
        self.art_people_list.itemClicked.connect(self._on_artist_item_clicked)
        fl.addWidget(self.art_people_list, 1)
        self.art_sub_stack.addWidget(fol_w)

        # Sub 2: Blocked artists
        blk_w = QWidget()
        bl = QVBoxLayout(blk_w)
        bl.setContentsMargins(0, 0, 0, 0)
        bl.setSpacing(6)
        lbl_blk = QLabel(
            "Engellenen sanatçılar Keşfet, Arama, Öneriler, Radyo ve Sıra listelerinden gizlenir. Engeli kaldırmak için tıklayın."
        )
        lbl_blk.setWordWrap(True)
        lbl_blk.setStyleSheet("color: #78828A; font-size: 11.5px;")
        bl.addWidget(lbl_blk)
        self.art_blocked_list = QListWidget()
        self.art_blocked_list.setObjectName("trackList")
        self.art_blocked_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.art_blocked_list.itemClicked.connect(self._on_blocked_item_clicked)
        bl.addWidget(self.art_blocked_list, 1)
        self.art_sub_stack.addWidget(blk_w)

        ml.addWidget(self.art_sub_stack, 1)
        self.art_stack.addWidget(main_w)

        # Page 1: Artist detail
        detail_w = QWidget()
        dl = QVBoxLayout(detail_w)
        dl.setContentsMargins(0, 0, 0, 0)
        dl.setSpacing(6)

        d_top = QHBoxLayout()
        d_top.setSpacing(5)
        btn_back = QPushButton("◀ Geri")
        btn_back.clicked.connect(self._back_from_artist_profile)
        self.lbl_art_detail_name = ElidedLabel("Sanatçı")
        self.lbl_art_detail_name.setStyleSheet("font-weight: bold; font-size: 15px;")
        self.btn_play_art = QPushButton("▶ Çal")
        self.btn_play_art.setProperty("active", "true")
        self.btn_play_art.setEnabled(False)
        self.btn_play_art.clicked.connect(self._play_all_artist)
        self.btn_shuffle_art = QPushButton("⇄ Karıştır")
        self.btn_shuffle_art.setProperty("shuffle", "true")
        self.btn_shuffle_art.setToolTip("Sanatçının tüm şarkılarını karıştırarak çal")
        self.btn_shuffle_art.setEnabled(False)
        self.btn_shuffle_art.clicked.connect(self._shuffle_all_artist)
        self.btn_art_unfollow = QPushButton("Takibi Bırak")
        self.btn_art_unfollow.clicked.connect(self._toggle_selected_artist_follow)
        self.btn_art_block = QPushButton("Engelle")
        self.btn_art_block.setStyleSheet("color: #FF5C5C; border-color: #3A2020;")
        self.btn_art_block.clicked.connect(self._block_selected_artist)
        d_top.addWidget(btn_back)
        d_top.addWidget(self.lbl_art_detail_name, 1)
        d_top.addWidget(self.btn_play_art)
        d_top.addWidget(self.btn_shuffle_art)
        d_top.addWidget(self.btn_art_unfollow)
        d_top.addWidget(self.btn_art_block)
        dl.addLayout(d_top)

        self.lbl_art_detail_status = QLabel("")
        self.lbl_art_detail_status.setTextFormat(Qt.PlainText)
        self.lbl_art_detail_status.setStyleSheet(
            "color: #00FF66; font-family: Consolas; font-size: 11px;"
        )
        self.lbl_art_detail_status.hide()
        dl.addWidget(self.lbl_art_detail_status)

        p_tabs = QHBoxLayout()
        self.btn_prof_latest = QPushButton("Son Şarkılar")
        self.btn_prof_latest.setProperty("active", "true")
        self.btn_prof_latest.clicked.connect(
            lambda: self._switch_artist_profile_tab("latest")
        )
        self.btn_prof_popular = QPushButton("Popüler")
        self.btn_prof_popular.setProperty("active", "false")
        self.btn_prof_popular.clicked.connect(
            lambda: self._switch_artist_profile_tab("popular")
        )
        self.btn_prof_all = QPushButton("Tüm Şarkılar")
        self.btn_prof_all.setProperty("active", "false")
        self.btn_prof_all.clicked.connect(
            lambda: self._switch_artist_profile_tab("all")
        )
        p_tabs.addWidget(self.btn_prof_latest, 1)
        p_tabs.addWidget(self.btn_prof_popular, 1)
        p_tabs.addWidget(self.btn_prof_all, 1)
        dl.addLayout(p_tabs)

        self.art_detail_list = QListWidget()
        self.art_detail_list.setObjectName("trackList")
        self.art_detail_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.art_detail_list.itemClicked.connect(self._on_art_detail_clicked)
        dl.addWidget(self.art_detail_list, 1)
        self.art_stack.addWidget(detail_w)

        return self.art_stack

    def _build_playlists_page(self) -> QWidget:
        self.pl_stack = QStackedWidget()

        # Page 0: Playlists overview
        overview = QWidget()
        ol = QVBoxLayout(overview)
        ol.setContentsMargins(0, 0, 0, 0)
        ol.setSpacing(8)

        btn_new = QPushButton("+ Yeni Liste Oluştur")
        btn_new.setProperty("active", "true")
        btn_new.clicked.connect(lambda: self._create_playlist_dialog())
        ol.addWidget(btn_new)

        self.pl_overview_list = QListWidget()
        self.pl_overview_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.pl_overview_list.itemClicked.connect(self._on_playlist_clicked)
        ol.addWidget(self.pl_overview_list, 1)
        self.pl_stack.addWidget(overview)

        # Page 1: Playlist detail
        detail = QWidget()
        dl = QVBoxLayout(detail)
        dl.setContentsMargins(0, 0, 0, 0)
        dl.setSpacing(6)

        d_top = QHBoxLayout()
        d_top.setSpacing(5)
        btn_back = QPushButton("◀ Geri")
        btn_back.clicked.connect(self._close_playlist_detail)
        self.lbl_pl_name = ElidedLabel("Liste")
        self.lbl_pl_name.setStyleSheet("font-weight: bold; font-size: 15px;")
        self.btn_pl_play_all = QPushButton("▶ Tümünü Çal")
        self.btn_pl_play_all.setProperty("active", "true")
        self.btn_pl_play_all.setEnabled(False)
        self.btn_pl_play_all.clicked.connect(self._play_all_playlist)
        self.btn_pl_shuffle = QPushButton("⇄ Karıştır")
        self.btn_pl_shuffle.setProperty("shuffle", "true")
        self.btn_pl_shuffle.setToolTip("Listedeki şarkıları karıştırarak çal")
        self.btn_pl_shuffle.setEnabled(False)
        self.btn_pl_shuffle.clicked.connect(self._shuffle_playlist)
        self.btn_del_pl = QPushButton("Sil")
        self.btn_del_pl.clicked.connect(self._delete_current_playlist)
        d_top.addWidget(btn_back)
        d_top.addWidget(self.lbl_pl_name, 1)
        d_top.addWidget(self.btn_pl_play_all)
        d_top.addWidget(self.btn_pl_shuffle)
        d_top.addWidget(self.btn_del_pl)
        dl.addLayout(d_top)

        self.lbl_pl_status = ElidedLabel("")
        self.lbl_pl_status.setStyleSheet(
            "color: #00FF66; font-family: Consolas; font-size: 11px;"
        )
        self.lbl_pl_status.hide()
        dl.addWidget(self.lbl_pl_status)

        self.pl_detail_list = QListWidget()
        self.pl_detail_list.setObjectName("trackList")
        self.pl_detail_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.pl_detail_list.itemClicked.connect(self._on_pl_track_clicked)
        dl.addWidget(self.pl_detail_list, 1)
        self.pl_stack.addWidget(detail)

        return self.pl_stack

    def _build_queue_page(self) -> QWidget:
        w = QWidget()
        l = QVBoxLayout(w)
        l.setContentsMargins(0, 0, 0, 0)
        l.setSpacing(6)
        q_hdr = QHBoxLayout()
        self.lbl_queue_status = ElidedLabel("Sıra boş")
        self.lbl_queue_status.setStyleSheet(
            "font-family: Consolas; color: #78828A; font-size: 11.5px; font-weight: bold;"
        )
        self.btn_queue_shuffle = QPushButton("⇄ Karıştır")
        self.btn_queue_shuffle.setProperty("shuffle", "true")
        self.btn_queue_shuffle.setToolTip(
            "Çalan şarkıyı kesmeden sıradaki şarkıları karıştır"
        )
        self.btn_queue_shuffle.setStyleSheet("padding: 4px 10px; font-size: 11px;")
        self.btn_queue_shuffle.setEnabled(False)
        self.btn_queue_shuffle.clicked.connect(self._shuffle_queue)
        q_hdr.addWidget(self.lbl_queue_status, 1)
        q_hdr.addWidget(self.btn_queue_shuffle)
        l.addLayout(q_hdr)
        self.queue_list = QListWidget()
        self.queue_list.setObjectName("trackList")
        self.queue_list.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.queue_list.itemClicked.connect(self._on_queue_clicked)
        l.addWidget(self.queue_list, 1)
        return w

    def _connect_signals(self) -> None:
        self.recs_loaded.connect(self._on_recs_loaded)
        self.discover_loaded.connect(self._on_discover_loaded)
        self.search_done.connect(self._on_search_done)
        self.playback_started.connect(self._on_playback_started)
        self.playback_error.connect(self._on_playback_error)
        self.similar_loaded.connect(self._on_similar_loaded)
        self.track_finished.connect(self._on_track_finished)
        self.artist_latest_loaded.connect(self._on_followed_latest_loaded)
        self.artist_search_done.connect(self._on_artist_search_done)
        self.artist_detail_loaded.connect(self._on_artist_detail_loaded)
        self.artist_follow_done.connect(self._refresh_artists_ui)
        self.link_metadata_loaded.connect(self._on_link_metadata_loaded)
        self.sync_received.connect(self._on_sync_received)
        self.auto_update_found.connect(self._on_auto_update_found)
        self.auto_update_progress.connect(self._on_auto_update_progress)
        self.auto_update_ready.connect(self._on_auto_update_ready)
        self.auto_update_error.connect(self._on_auto_update_error)
        self.sb_segments_loaded.connect(self._on_sb_segments_loaded)
        self.cache_download_done.connect(self._on_cache_download_done)

    def _switch_tab(self, index: int) -> None:
        self.stack.setCurrentIndex(index)
        for i, b in enumerate(self.tab_btns):
            b.setProperty("active", "true" if i == index else "false")
            b.style().unpolish(b)
            b.style().polish(b)
        if index == 1:
            self.art_stack.setCurrentIndex(0)
            self._refresh_artists_ui()
            if self.show_latest_artists_view and not self.followed_latest_tracks:
                self._load_followed_latest()
        elif index == 2:
            self._close_playlist_detail()
            self._render_playlists_overview()
        elif index == 3:
            self._render_queue()

    def _load_discover_feed(self, genre: str = "Tümü") -> None:
        self.active_discover_genre = genre
        for g, btn in self.genre_btns.items():
            btn.setProperty("active", "true" if g == genre else "false")
            btn.style().unpolish(btn)
            btn.style().polish(btn)
        if not self.showing_search:
            self.lbl_feed_title.setText(f"KEŞFET • {genre.upper()} (yükleniyor...)")

        def worker() -> None:
            feed = self.backend.get_discover_feed(genre=genre)
            self.discover_loaded.emit(feed)

        threading.Thread(target=worker, daemon=True).start()

    def _on_discover_loaded(self, feed: dict) -> None:
        if feed.get("genre") != self.active_discover_genre:
            return
        self.discover_new_tracks = list(feed.get("new_tracks", []))
        self.discover_trending_tracks = list(feed.get("trending_tracks", []))
        combined: list[Track] = []
        seen: set[str] = set()
        for t in self.discover_new_tracks + self.discover_trending_tracks:
            if t.video_id not in seen:
                seen.add(t.video_id)
                combined.append(t)
        self.recommendations = combined
        self.discover_artists = list(feed.get("artists", []))
        if not self.showing_search:
            label = (
                "KEŞFET • YENİ ÇIKANLAR & TRENDLER"
                if self.active_discover_genre == "Tümü"
                else f"KEŞFET • {self.active_discover_genre.upper()}"
            )
            self.lbl_feed_title.setText(label)
            self.lbl_discover_status.hide()
            self._render_discover_artists()
            self._render_discover()

    def _load_recommendations(self) -> None:
        self._load_discover_feed(self.active_discover_genre)

    def _on_recs_loaded(self, recs: list[Track]) -> None:
        self.recommendations = list(recs)
        self.discover_new_tracks = []
        self.discover_trending_tracks = []
        if not self.showing_search:
            self.lbl_feed_title.setText("ÖNERİLENLER")
            self.lbl_discover_status.hide()
            self._render_discover()

    def _run_search(self) -> None:
        q = self.search_input.text().strip()
        if not q:
            return
        link_vid = extract_youtube_video_id(q)
        if link_vid:
            placeholder = Track(
                video_id=link_vid,
                title=f"YouTube ({link_vid})",
                artist="bilgi alınıyor...",
                source_type="LINK",
            )
            self.lbl_discover_status.setText(f"YouTube bağlantısı oynatılıyor: {link_vid}")
            self.lbl_discover_status.show()
            self._play_track(placeholder, from_list=[placeholder])

            def meta_worker() -> None:
                info = self.backend.get_track_info(link_vid)
                if info is not None:
                    self.link_metadata_loaded.emit(info)

            threading.Thread(target=meta_worker, daemon=True).start()
            return

        self.showing_search = True
        self.search_results = []
        self.lbl_feed_title.setText(f'ARAMA: "{q}" (aranıyor...)')
        self.lbl_discover_status.hide()
        self._update_discover_action_buttons()

        def worker() -> None:
            res = self.backend.search(q)
            arts = self.backend.search_artists(q)[:4]
            self.search_done.emit(res, arts, q)

        threading.Thread(target=worker, daemon=True).start()

    def _on_link_metadata_loaded(self, info: Track) -> None:
        if not isinstance(info, Track):
            return
        updated = False
        for i, t in enumerate(self.queue):
            if t.video_id == info.video_id:
                self.queue[i] = info
                updated = True
        if updated:
            cur = self.current_track
            if cur and cur.video_id == info.video_id:
                self.lbl_title.setText(info.title)
                if not self._buffering:
                    self.lbl_artist.setText(info.artist)
                self.lbl_dur.setText(Track.format_duration(info.duration_seconds or 0))
            self._render_queue()

    def _clear_search(self) -> None:
        self.search_input.clear()
        self.showing_search = False
        self.search_artists_results = []
        label = (
            "KEŞFET • YENİ ÇIKANLAR & TRENDLER"
            if self.active_discover_genre == "Tümü"
            else f"KEŞFET • {self.active_discover_genre.upper()}"
        )
        self.lbl_feed_title.setText(label)
        self.lbl_discover_status.hide()
        self._render_discover_artists()
        self._render_discover()

    def _on_search_done(self, results: list[Track], artists: list, q: str) -> None:
        self.search_results = list(results)
        self.search_artists_results = artists
        if self.showing_search:
            visible = self._dedupe_visible_tracks(self.search_results)
            self.lbl_feed_title.setText(f'ARAMA: "{q}" ({len(visible)} sonuç)')
            self.lbl_discover_status.hide()
            self._render_discover_artists()
            self._render_discover()

    def _render_discover_artists(self) -> None:
        while self.discover_artists_row.count():
            child = self.discover_artists_row.takeAt(0)
            if child.widget():
                child.widget().deleteLater()
        if self.showing_search:
            items = [
                (a, n)
                for a, n in self.search_artists_results
                if not self.store.is_artist_blocked(a, n)
            ][:4]
            self.lbl_discover_artists.setText("SANATÇILAR")
        else:
            items = [
                (a, n)
                for a, n, _ in self.discover_artists
                if not self.store.is_artist_blocked(a, n)
            ][:4]
            self.lbl_discover_artists.setText("POPÜLER & YENİ SANATÇILAR")
        if not items:
            self.discover_artists_box.hide()
            return
        for aid, name in items:
            btn = QPushButton(f"👤 {name}")
            btn.setProperty("active", "true")
            btn.setToolTip("Profili aç • Sağ tık: Takip Et / Engelle")
            btn.setContextMenuPolicy(Qt.CustomContextMenu)
            btn.customContextMenuRequested.connect(
                lambda pos, b=btn, a=aid, n=name: self._show_artist_context_menu(
                    a, n, b.mapToGlobal(pos), return_tab=0
                )
            )
            btn.clicked.connect(
                lambda _, a=aid, n=name: self._open_artist_profile(a, n, return_tab=0)
            )
            self.discover_artists_row.addWidget(btn)
        self.discover_artists_row.addStretch()
        self.discover_artists_box.show()

    def _populate_track_list(
        self,
        widget: QListWidget,
        tracks: list[Track],
        remove_mode: bool = False,
        on_remove=None,
    ) -> None:
        widget.clear()
        fav_ids = {t.video_id for t in self.store.get_favorites()}
        cur_id = self.current_track.video_id if self.current_track else None
        for idx, track in enumerate(tracks):
            item = QListWidgetItem(widget)
            item.setData(Qt.UserRole, track)
            row = TrackItemWidget(
                index=idx,
                track=track,
                is_current=(track.video_id == cur_id),
                is_fav=(track.video_id in fav_ids),
                on_fav=self._toggle_favorite,
                on_menu=self._show_track_menu,
                remove_mode=remove_mode,
                on_remove=on_remove,
            )
            item.setSizeHint(QSize(0, max(row.sizeHint().height() + 8, 60)))
            widget.addItem(item)
            widget.setItemWidget(item, row)

    def _dedupe_visible_tracks(self, tracks: list[Track]) -> list[Track]:
        visible: list[Track] = []
        seen: set[str] = set()
        for t in tracks:
            if not isinstance(t, Track):
                continue
            vid = (t.video_id or "").strip()
            if not vid or vid in seen or self.store.is_track_blocked(t):
                continue
            seen.add(vid)
            visible.append(t)
        return visible

    def _has_artist_shuffle_tracks(self) -> bool:
        profile = self.selected_artist_profile
        if not isinstance(profile, dict):
            return False
        for keys in (("all", "all_tracks"), ("popular", "popular_tracks"), ("latest", "latest_tracks")):
            for key in keys:
                raw_list = profile.get(key)
                if not isinstance(raw_list, list):
                    continue
                for track in raw_list:
                    if isinstance(track, Track) and track.video_id and not self.store.is_track_blocked(track):
                        return True
        return False

    def _update_discover_action_buttons(self) -> None:
        if self.showing_search:
            self.btn_discover_new_shuffle.hide()
            self.btn_discover_trend_shuffle.hide()
            self.btn_discover_shuffle.hide()
            self.btn_discover_refresh.hide()
            self.btn_search_shuffle.show()
            self.btn_search_shuffle.setEnabled(
                bool(self._dedupe_visible_tracks(self.search_results))
            )
        else:
            self.btn_search_shuffle.hide()
            self.btn_discover_new_shuffle.show()
            self.btn_discover_trend_shuffle.show()
            self.btn_discover_shuffle.show()
            self.btn_discover_refresh.show()
            self.btn_discover_new_shuffle.setEnabled(
                bool(self._dedupe_visible_tracks(self.discover_new_tracks))
            )
            self.btn_discover_trend_shuffle.setEnabled(
                bool(self._dedupe_visible_tracks(self.discover_trending_tracks))
            )
            self.btn_discover_shuffle.setEnabled(
                bool(self._dedupe_visible_tracks(self.recommendations))
            )

    def _update_artist_action_buttons(self) -> None:
        self.btn_play_art.setEnabled(bool(self._dedupe_visible_tracks(self.selected_artist_tracks)))
        self.btn_shuffle_art.setEnabled(self._has_artist_shuffle_tracks())

    def _update_followed_latest_action_buttons(self) -> None:
        self.btn_followed_latest_shuffle.setEnabled(
            bool(self._dedupe_visible_tracks(self.followed_latest_tracks))
        )

    def _update_playlist_action_buttons(self) -> None:
        has_playable = bool(self._dedupe_visible_tracks(self.playlist_tracks))
        self.btn_pl_play_all.setEnabled(has_playable)
        self.btn_pl_shuffle.setEnabled(has_playable)

    def _can_shuffle_queue(self) -> bool:
        if 0 <= self.current_index < len(self.queue):
            return (len(self.queue) - self.current_index - 1) > 1
        return len(self.queue) > 1

    def _update_queue_action_buttons(self) -> None:
        can_shuffle = self._can_shuffle_queue()
        self.btn_queue_shuffle.setEnabled(can_shuffle)
        self.btn_dock_shuffle.setEnabled(can_shuffle)

    def _shuffle_discover(self, mode: str = "combined") -> None:
        if mode == "new":
            source = self.discover_new_tracks
            label = "Yeni Çıkanlar"
        elif mode == "trend":
            source = self.discover_trending_tracks
            label = "Trendler"
        else:
            source = self.recommendations
            label = "Keşfet"
        shuffled = shuffle_tracks(
            source, blocked_artists=self.store.get_blocked_artists()
        )
        if not shuffled:
            self.lbl_discover_status.setText("Çalınabilir şarkı bulunamadı.")
            self.lbl_discover_status.show()
            self._update_discover_action_buttons()
            return
        self.lbl_discover_status.setText(
            f"{label} — {len(shuffled)} şarkı karıştırılarak çalınıyor"
        )
        self.lbl_discover_status.show()
        self._play_track(shuffled[0], from_list=shuffled)

    def _shuffle_search(self) -> None:
        shuffled = shuffle_tracks(
            self.search_results, blocked_artists=self.store.get_blocked_artists()
        )
        if not shuffled:
            self.lbl_discover_status.setText("Çalınabilir arama sonucu bulunamadı.")
            self.lbl_discover_status.show()
            self._update_discover_action_buttons()
            return
        self.lbl_discover_status.setText(
            f"Arama — {len(shuffled)} şarkı karıştırılarak çalınıyor"
        )
        self.lbl_discover_status.show()
        self._play_track(shuffled[0], from_list=shuffled)

    def _shuffle_followed_latest(self) -> None:
        shuffled = shuffle_tracks(
            self.followed_latest_tracks,
            blocked_artists=self.store.get_blocked_artists(),
        )
        if not shuffled:
            self.lbl_art_status.setText("Çalınabilir şarkı bulunamadı.")
            self._update_followed_latest_action_buttons()
            return
        self.lbl_art_status.setText(f"{len(shuffled)} şarkı karıştırılarak çalınıyor")
        self._play_track(shuffled[0], from_list=shuffled)

    def _shuffle_playlist(self) -> None:
        shuffled = shuffle_tracks(
            self.playlist_tracks,
            blocked_artists=self.store.get_blocked_artists(),
        )
        if not shuffled:
            self.lbl_pl_status.setText("Çalınabilir şarkı bulunamadı.")
            self.lbl_pl_status.show()
            self._update_playlist_action_buttons()
            return
        self.lbl_pl_status.setText(
            f"{self.lbl_pl_name.text()} — {len(shuffled)} şarkı karıştırılarak çalınıyor"
        )
        self.lbl_pl_status.show()
        self._play_track(shuffled[0], from_list=shuffled)

    def _shuffle_queue(self) -> None:
        new_queue, count = shuffle_upcoming_queue(
            self.queue,
            self.current_index,
            blocked_artists=self.store.get_blocked_artists(),
            deduplicate=True,
        )
        scrubbed = len(new_queue) != len(self.queue)
        if count <= 0 and not scrubbed:
            self._update_queue_action_buttons()
            return
        has_active = 0 <= self.current_index < len(new_queue)
        self.queue = new_queue
        self._render_queue()
        if count > 0:
            self.lbl_queue_status.setText(
                f"Sıradaki {count} şarkı karıştırıldı"
                if has_active
                else f"{count} şarkı karıştırıldı"
            )
        if has_active:
            self._prefetch_next_track()

    def _render_discover(self) -> None:
        raw_tracks = self.search_results if self.showing_search else self.recommendations
        tracks = self._dedupe_visible_tracks(raw_tracks)
        self._populate_track_list(self.discover_list, tracks)
        self._update_discover_action_buttons()

    def _render_queue(self) -> None:
        self.tab_btns[3].setText(f"Sıra ({len(self.queue)})")
        self._populate_track_list(self.queue_list, self.queue)
        if not self.queue:
            self.lbl_queue_status.setText("Sıra boş")
        elif 0 <= self.current_index < len(self.queue):
            upcoming = len(self.queue) - self.current_index - 1
            self.lbl_queue_status.setText(
                f"{len(self.queue)} şarkı • {upcoming} sırada"
            )
        else:
            self.lbl_queue_status.setText(f"{len(self.queue)} şarkı")
        self._update_queue_action_buttons()

    def _switch_artist_sub(self, tab_idx: int) -> None:
        if isinstance(tab_idx, bool):
            tab_idx = 0 if tab_idx else 1
        self.show_latest_artists_view = tab_idx == 0
        self.art_sub_stack.setCurrentIndex(tab_idx)
        for idx, b in enumerate(
            (self.btn_art_latest, self.btn_art_followed, self.btn_art_blocked)
        ):
            b.setProperty("active", "true" if idx == tab_idx else "false")
            b.style().unpolish(b)
            b.style().polish(b)
        if tab_idx == 0 and not self.followed_latest_tracks:
            self._load_followed_latest()
        else:
            self._refresh_artists_ui()

    def _refresh_artists_ui(self) -> None:
        followed = self.store.get_followed_artists()
        blocked = self.store.get_blocked_artists()
        self.btn_art_followed.setText(f"Takip ({len(followed)})")
        self.btn_art_blocked.setText(f"Engelli ({len(blocked)})")
        self.art_people_list.clear()
        if self.art_search_input.text().strip():
            for aid, name in self.artist_search_results:
                if self.store.is_artist_blocked(aid, name):
                    continue
                is_fol = self.store.is_artist_followed(aid, name)
                tag = "✓ Takip Ediliyor" if is_fol else "+ Takip Et"
                it = QListWidgetItem(f"👤  {name}   [{tag}]")
                it.setData(Qt.UserRole, (aid, name))
                self.art_people_list.addItem(it)
        else:
            for aid, name in followed:
                it = QListWidgetItem(f"👤  {name}   [Aç / Şarkılar]")
                it.setData(Qt.UserRole, (aid, name))
                self.art_people_list.addItem(it)

        self.art_blocked_list.clear()
        for bkey, bid, bname in blocked:
            it = QListWidgetItem(f"⊘  {bname}   [Engeli Kaldır]")
            it.setData(Qt.UserRole, (bkey, bid, bname))
            self.art_blocked_list.addItem(it)

    def _on_blocked_item_clicked(self, item: QListWidgetItem) -> None:
        bkey, bid, bname = item.data(Qt.UserRole)
        self.store.unblock_artist(artist_key=bkey, artist_id=bid, name=bname)
        self._refresh_artists_ui()
        self._render_discover_artists()
        self._render_discover()
        self._update_artist_action_buttons()
        self._update_followed_latest_action_buttons()
        self._update_playlist_action_buttons()

    def _block_artist_and_refresh(
        self, artist_id: str | None, artist_name: str, close_profile: bool = False
    ) -> None:
        if not _ask_plain_question(
            self,
            "Sanatçıyı Engelle",
            f'"{artist_name}" engellensin mi?\n\nŞarkıları Keşfet, Öneriler, Arama, Radyo ve Sıra listelerinden gizlenecek.',
        ):
            return
        self.store.block_artist(artist_id, artist_name)
        # Drop blocked artist songs from active queue cleanly.
        cur = self.current_track
        cur_blocked = bool(cur and self.store.is_track_blocked(cur))
        removed_before = sum(
            1
            for i, t in enumerate(self.queue)
            if i < self.current_index and self.store.is_track_blocked(t)
        )
        self.queue = [t for t in self.queue if not self.store.is_track_blocked(t)]
        if not self.queue:
            self.current_index = -1
            if cur_blocked:
                self.player.stop()
                self.lbl_audio_quality.hide()
                self._sync_progress_timer()
        elif cur_blocked:
            self.current_index = max(
                0, min(self.current_index - removed_before, len(self.queue) - 1)
            )
            self._start_current()
        elif self.current_index >= 0:
            self.current_index = max(
                0, min(self.current_index - removed_before, len(self.queue) - 1)
            )
        if close_profile:
            self._back_from_artist_profile()
        elif self.art_stack.currentIndex() == 1:
            self._switch_artist_profile_tab(self.artist_profile_tab, reload_list=True)
        self.followed_latest_tracks = self._dedupe_visible_tracks(
            self.followed_latest_tracks
        )
        self._populate_track_list(self.art_latest_list, self.followed_latest_tracks)
        self._update_followed_latest_action_buttons()
        self._refresh_artists_ui()
        self._render_discover_artists()
        self._render_discover()
        self._render_queue()
        self._update_artist_action_buttons()
        self._update_playlist_action_buttons()
        if self.current_track is not None and not cur_blocked:
            self._prefetch_next_track()

    def _load_followed_latest(self) -> None:
        followed = self.store.get_followed_artists()
        if not followed:
            self.followed_latest_tracks = []
            self.lbl_art_status.setText(
                "Henüz takip ettiğiniz sanatçı yok — Takip sekmesinden ekleyin"
            )
            self._populate_track_list(self.art_latest_list, [])
            self._update_followed_latest_action_buttons()
            return
        self.lbl_art_status.setText("Son şarkılar getiriliyor...")
        self.btn_followed_latest_shuffle.setEnabled(False)

        def worker() -> None:
            combined: list[Track] = []
            seen: set[str] = set()
            for aid, name in followed[:10]:
                for t in self.backend.get_artist_latest_tracks(
                    aid, artist_name=name, max_tracks=5
                ):
                    if t.video_id not in seen:
                        seen.add(t.video_id)
                        combined.append(t)
            self.artist_latest_loaded.emit(combined)

        threading.Thread(target=worker, daemon=True).start()

    def _on_followed_latest_loaded(self, tracks: list[Track]) -> None:
        visible = self._dedupe_visible_tracks(tracks)
        self.followed_latest_tracks = visible
        self.lbl_art_status.setText(
            f"Takip edilen sanatçılardan {len(visible)} şarkı"
            if visible
            else "Şarkı bulunamadı"
        )
        self._populate_track_list(self.art_latest_list, visible)
        self._update_followed_latest_action_buttons()

    def _run_artist_search(self) -> None:
        q = self.art_search_input.text().strip()
        if not q:
            return

        def worker() -> None:
            res = self.backend.search_artists(q)
            self.artist_search_done.emit(res)

        threading.Thread(target=worker, daemon=True).start()

    def _clear_artist_search(self) -> None:
        self.art_search_input.clear()
        self.artist_search_results = []
        self._refresh_artists_ui()

    def _on_artist_search_done(self, results: list) -> None:
        self.artist_search_results = results
        self._refresh_artists_ui()

    def _on_artist_item_clicked(self, item: QListWidgetItem) -> None:
        aid, name = item.data(Qt.UserRole)
        self._open_artist_profile(aid, name, return_tab=1)

    def _open_artist_profile(
        self, aid: str, name: str, return_tab: int = 1
    ) -> None:
        self.profile_return_tab = return_tab
        self.selected_artist = (aid, name)
        self.lbl_art_detail_name.setText(name)
        self.lbl_art_detail_status.clear()
        self.lbl_art_detail_status.hide()
        is_fol = self.store.is_artist_followed(aid, name)
        self.btn_art_unfollow.setText("Takibi Bırak" if is_fol else "+ Takip Et")
        self.selected_artist_profile = {"latest": [], "popular": [], "all": []}
        self.selected_artist_tracks = []
        self.art_detail_list.clear()
        self._update_artist_action_buttons()
        self._switch_artist_profile_tab("latest", reload_list=False)

        self.stack.setCurrentIndex(1)
        for i, b in enumerate(self.tab_btns):
            b.setProperty("active", "true" if i == 1 else "false")
            b.style().unpolish(b)
            b.style().polish(b)
        self.art_stack.setCurrentIndex(1)

        def worker() -> None:
            profile = self.backend.get_artist_profile(aid, artist_name=name)
            self.artist_detail_loaded.emit(aid, profile)

        threading.Thread(target=worker, daemon=True).start()

    def _back_from_artist_profile(self) -> None:
        self.art_stack.setCurrentIndex(0)
        if self.profile_return_tab != 1:
            self._switch_tab(self.profile_return_tab)

    def _switch_artist_profile_tab(
        self, tab_key: str, reload_list: bool = True
    ) -> None:
        self.artist_profile_tab = tab_key
        mapping = {
            "latest": self.btn_prof_latest,
            "popular": self.btn_prof_popular,
            "all": self.btn_prof_all,
        }
        for key, btn in mapping.items():
            btn.setProperty("active", "true" if key == tab_key else "false")
            btn.style().unpolish(btn)
            btn.style().polish(btn)
        if reload_list:
            tracks = self._dedupe_visible_tracks(
                self.selected_artist_profile.get(tab_key) or []
            )
            if tab_key == "latest" and not tracks:
                tracks = self._dedupe_visible_tracks(
                    self.selected_artist_profile.get("popular") or []
                )
            self.selected_artist_tracks = tracks
            self._populate_track_list(self.art_detail_list, tracks)
            self._update_artist_action_buttons()

    def _on_artist_detail_loaded(self, artist_id: str, profile: dict) -> None:
        if not self.selected_artist or self.selected_artist[0] != artist_id:
            return
        self.selected_artist_profile = profile
        self._switch_artist_profile_tab(self.artist_profile_tab, reload_list=True)

    def _play_all_artist(self) -> None:
        tracks = self._dedupe_visible_tracks(self.selected_artist_tracks)
        if not tracks:
            self.lbl_art_detail_status.setText("Çalınabilir şarkı bulunamadı.")
            self.lbl_art_detail_status.show()
            self._update_artist_action_buttons()
            return
        self._play_track(tracks[0], from_list=tracks)

    def _shuffle_all_artist(self) -> None:
        shuffled = collect_artist_shuffle_tracks(
            self.selected_artist_profile,
            is_blocked=self.store.is_track_blocked,
        )
        if not shuffled:
            self.lbl_art_detail_status.setText("Çalınabilir şarkı bulunamadı.")
            self.lbl_art_detail_status.show()
            self._update_artist_action_buttons()
            return
        artist_name = self.selected_artist[1] if self.selected_artist else self.lbl_art_detail_name.text()
        self.lbl_art_detail_status.setText(
            f"{artist_name} — {len(shuffled)} şarkı karıştırılarak çalınıyor"
        )
        self.lbl_art_detail_status.show()
        self._play_track(shuffled[0], from_list=shuffled)

    def _toggle_selected_artist_follow(self) -> None:
        if not self.selected_artist:
            return
        aid, name = self.selected_artist
        if self.store.is_artist_followed(aid, name):
            self.store.unfollow_artist(aid)
            self.btn_art_unfollow.setText("+ Takip Et")
        else:
            self.store.follow_artist(aid, name)
            self.btn_art_unfollow.setText("Takibi Bırak")
        self._refresh_artists_ui()

    def _block_selected_artist(self) -> None:
        if not self.selected_artist:
            return
        aid, name = self.selected_artist
        self._block_artist_and_refresh(aid, name, close_profile=True)

    def _on_art_latest_clicked(self, item: QListWidgetItem) -> None:
        track: Track = item.data(Qt.UserRole)
        self._play_track(track, from_list=self.followed_latest_tracks)

    def _on_art_detail_clicked(self, item: QListWidgetItem) -> None:
        track: Track = item.data(Qt.UserRole)
        self._play_track(track, from_list=self.selected_artist_tracks)

    def _render_playlists_overview(self) -> None:
        self.pl_overview_list.clear()
        fav_count = len(self.store.get_favorites())
        fav_item = QListWidgetItem(f"★  Favorilerim  ({fav_count} şarkı)")
        fav_item.setData(Qt.UserRole, ("fav", None))
        self.pl_overview_list.addItem(fav_item)

        for pid, name, count in self.store.get_playlists():
            it = QListWidgetItem(f"♫  {name}  ({count} şarkı)")
            it.setData(Qt.UserRole, ("pl", (pid, name)))
            self.pl_overview_list.addItem(it)

    def _on_playlist_clicked(self, item: QListWidgetItem) -> None:
        kind, payload = item.data(Qt.UserRole)
        self.lbl_pl_status.clear()
        self.lbl_pl_status.hide()
        if kind == "fav":
            self.showing_favorites = True
            self.active_playlist_id = None
            self.lbl_pl_name.setText("Favorilerim")
            self.btn_del_pl.hide()
            self.playlist_tracks = self.store.get_favorites()
            self._populate_track_list(self.pl_detail_list, self.playlist_tracks)
        else:
            pid, name = payload
            self.showing_favorites = False
            self.active_playlist_id = pid
            self.lbl_pl_name.setText(name)
            self.btn_del_pl.show()
            self.playlist_tracks = self.store.get_playlist_tracks(pid)
            self._populate_track_list(
                self.pl_detail_list,
                self.playlist_tracks,
                remove_mode=True,
                on_remove=self._remove_from_active_playlist,
            )
        self._update_playlist_action_buttons()
        self.pl_stack.setCurrentIndex(1)

    def _close_playlist_detail(self) -> None:
        self.pl_stack.setCurrentIndex(0)

    def _play_all_playlist(self) -> None:
        tracks = self._dedupe_visible_tracks(self.playlist_tracks)
        if not tracks:
            self.lbl_pl_status.setText("Çalınabilir şarkı bulunamadı.")
            self.lbl_pl_status.show()
            self._update_playlist_action_buttons()
            return
        self._play_track(tracks[0], from_list=tracks)

    def _delete_current_playlist(self) -> None:
        if self.active_playlist_id is None:
            return
        if not _ask_plain_question(
            self,
            "Listeyi Sil",
            f'"{self.lbl_pl_name.text()}" listesini silmek istediğinize emin misiniz?',
        ):
            return
        self.store.delete_playlist(self.active_playlist_id)
        self.active_playlist_id = None
        self._close_playlist_detail()
        self._render_playlists_overview()

    def _remove_from_active_playlist(self, track: Track) -> None:
        if self.active_playlist_id is None:
            return
        self.store.remove_track_from_playlist(self.active_playlist_id, track.video_id)
        self.playlist_tracks = self.store.get_playlist_tracks(self.active_playlist_id)
        self._populate_track_list(
            self.pl_detail_list,
            self.playlist_tracks,
            remove_mode=True,
            on_remove=self._remove_from_active_playlist,
        )
        self._update_playlist_action_buttons()

    def _create_playlist_dialog(self, add_track: Track | None = None) -> None:
        name, ok = QInputDialog.getText(
            self, "Yeni Liste", "Liste adı (örn: Gece, Spor):"
        )
        if ok and name.strip():
            pid = self.store.create_playlist(name.strip())
            if add_track is not None:
                self.store.add_track_to_playlist(pid, add_track)
            self._render_playlists_overview()

    def _show_artist_context_menu(
        self, aid: str, name: str, global_pos, return_tab: int = 1
    ) -> None:
        menu = QMenu(self)
        act_open = menu.addAction("Profili Aç")
        is_fol = self.store.is_artist_followed(aid, name)
        act_follow = menu.addAction(
            f"Takibi Bırak: {name}" if is_fol else f"Takip Et: {name}"
        )
        act_block = menu.addAction(f"Sanatçıyı Engelle: {name}")
        chosen = menu.exec_(global_pos)
        if chosen is None:
            return
        if chosen == act_open:
            self._open_artist_profile(aid, name, return_tab=return_tab)
        elif chosen == act_follow:
            if is_fol:
                self.store.unfollow_artist(aid)
            else:
                self.store.follow_artist(aid, name)
            self._refresh_artists_ui()
        elif chosen == act_block:
            self._block_artist_and_refresh(aid, name)

    def _on_artist_list_context_menu(self, pos) -> None:
        item = self.art_people_list.itemAt(pos)
        if item is None:
            return
        aid, name = item.data(Qt.UserRole)
        self._show_artist_context_menu(
            aid, name, self.art_people_list.mapToGlobal(pos), return_tab=1
        )

    def _show_track_menu(self, track: Track, anchor: QWidget) -> None:
        menu = QMenu(self)
        act_queue = menu.addAction("Sıraya Ekle")
        is_fol = self.store.is_artist_followed(track.artist_id, track.artist)
        act_follow = menu.addAction(
            f"Takibi Bırak: {track.artist}"
            if is_fol
            else f"Sanatçıyı Takip Et: {track.artist}"
        )
        act_block = menu.addAction(f"Sanatçıyı Engelle: {track.artist}")
        is_cached = self.audio_cache.has_cached(track.video_id)
        act_cache = menu.addAction(
            "Önbellekten Sil (Önbellekte)" if is_cached else "Önbelleğe İndir (↓)"
        )
        act_cache_mgr = menu.addAction("Önbellek Yönetimi...")
        act_new = menu.addAction("+ Yeni Liste Oluştur ve Ekle")
        menu.addSeparator()

        pl_actions = {}
        for pid, name, _ in self.store.get_playlists():
            pl_actions[menu.addAction(f"Listeye Ekle: {name}")] = pid

        chosen = menu.exec_(anchor.mapToGlobal(anchor.rect().bottomLeft()))
        if chosen is None:
            return
        if chosen == act_queue:
            if all(t.video_id != track.video_id for t in self.queue):
                self.queue.append(track)
                self._render_queue()
        elif chosen == act_follow:
            def follow_worker() -> None:
                if is_fol:
                    for aid, aname in self.store.get_followed_artists():
                        if (track.artist_id and aid == track.artist_id) or (
                            aname.strip().lower() == track.artist.strip().lower()
                        ):
                            self.store.unfollow_artist(aid)
                            break
                else:
                    aid = track.artist_id
                    aname = track.artist
                    if not aid:
                        found = self.backend.resolve_artist_by_name(track.artist)
                        if found:
                            aid, aname = found
                    if aid:
                        self.store.follow_artist(aid, aname)
                self.artist_follow_done.emit()

            threading.Thread(target=follow_worker, daemon=True).start()
        elif chosen == act_block:
            self._block_artist_and_refresh(track.artist_id, track.artist)
        elif chosen == act_cache:
            if is_cached:
                self.audio_cache.remove(track.video_id)
                self._update_cache_button()
            else:
                self._download_track_to_cache(track)
        elif chosen == act_cache_mgr:
            self._show_cache_dialog()
        elif chosen == act_new:
            self._create_playlist_dialog(add_track=track)
        elif chosen in pl_actions:
            self.store.add_track_to_playlist(pl_actions[chosen], track)

    def _toggle_favorite(self, track: Track) -> None:
        self.store.toggle_favorite(track)
        self._render_discover()
        self._render_queue()
        if self.pl_stack.currentIndex() == 1 and self.showing_favorites:
            self.playlist_tracks = self.store.get_favorites()
            self._populate_track_list(self.pl_detail_list, self.playlist_tracks)
            self._update_playlist_action_buttons()

    def _on_discover_clicked(self, item: QListWidgetItem) -> None:
        track: Track = item.data(Qt.UserRole)
        raw_tracks = self.search_results if self.showing_search else self.recommendations
        tracks = self._dedupe_visible_tracks(raw_tracks)
        self._play_track(track, from_list=tracks)

    def _on_pl_track_clicked(self, item: QListWidgetItem) -> None:
        track: Track = item.data(Qt.UserRole)
        playable: list[Track] = []
        seen: set[str] = set()
        for t in self.playlist_tracks:
            if not isinstance(t, Track):
                continue
            vid = (t.video_id or "").strip()
            if not vid or vid in seen:
                continue
            if not self.store.is_track_blocked(t) or vid == track.video_id:
                seen.add(vid)
                playable.append(t)
        self._play_track(track, from_list=playable)

    def _on_queue_clicked(self, item: QListWidgetItem) -> None:
        track: Track = item.data(Qt.UserRole)
        self._play_track(track)

    def _play_track(self, track: Track, from_list: list[Track] | None = None) -> None:
        if from_list:
            deduped: list[Track] = []
            seen: set[str] = set()
            for t in from_list:
                if isinstance(t, Track) and t.video_id and t.video_id not in seen:
                    seen.add(t.video_id)
                    deduped.append(t)
            self.queue = deduped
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

        self._start_current()

    def _start_current(self) -> None:
        track = self.current_track
        if not track:
            return
        self._play_generation += 1
        gen = self._play_generation
        self._buffering = True
        self._playing_from_cache = False
        self._sb_video_id = track.video_id
        self._sb_segments = []
        self._sb_handled_uuids.clear()
        self._sb_active_segment = None
        self._sb_showing_notice = False
        self.sb_bar.hide()
        self.lbl_title.setText(track.title)
        self.lbl_artist.setText("bağlanıyor...")
        self.lbl_audio_quality.hide()
        self.btn_play.setText("||")
        self._update_cache_button()
        self._sync_progress_timer()
        self._render_discover()
        self._render_queue()

        low_data = self.low_data
        loudness_enabled = self.loudness_normalization
        self._active_low_data = low_data
        cached_path = self.audio_cache.get_cached_path(track.video_id)

        def worker() -> None:
            try:
                loudness_db = self.backend.get_audio_loudness_db(track.video_id)
                vol_filter = loudness_db_to_volume_filter(
                    loudness_db, enabled=loudness_enabled
                )
                if cached_path is not None:
                    if gen != self._play_generation:
                        return
                    self.player.play_local_file(
                        cached_path,
                        allowed_dir=self.audio_cache.cache_dir,
                        volume_filter=vol_filter,
                    )
                    self._playing_from_cache = True
                else:
                    url = self.backend.resolve_audio_url(track.video_id, low_data=low_data)
                    if gen != self._play_generation:
                        return
                    loudness_db = self.backend.get_audio_loudness_db(track.video_id)
                    vol_filter = loudness_db_to_volume_filter(
                        loudness_db, enabled=loudness_enabled
                    )
                    self.player.play_url(url, volume_filter=vol_filter)
                    self._playing_from_cache = False
                if gen != self._play_generation:
                    return
                self.store.record_history(track)
                self.playback_started.emit(track, gen)
            except Exception as exc:
                self.playback_error.emit(sanitize_error_message(exc), gen)

        threading.Thread(target=worker, daemon=True).start()

        if self.sponsorblock_mode != "off":
            self._fetch_sponsorblock_for_track(track.video_id)

        if (
            self.auto_radio
            and not self._similar_fetching
            and len(self.queue) - self.current_index <= 2
        ):
            self._similar_fetching = True

            def similar_worker() -> None:
                try:
                    self.similar_loaded.emit(self.backend.get_similar(track.video_id))
                except Exception:
                    self.similar_loaded.emit([])

            threading.Thread(target=similar_worker, daemon=True).start()

    def _sync_progress_timer(self) -> None:
        should_run = self.player.is_playing and not self.isMinimized()
        if should_run:
            if not self._timer.isActive():
                self._timer.start(500)
        elif self._timer.isActive():
            self._timer.stop()

    def _on_playback_started(self, track: Track, gen: int) -> None:
        if gen != self._play_generation:
            return
        self._buffering = False
        self.lbl_title.setText(track.title)
        self.lbl_artist.setText(track.artist)
        if self._playing_from_cache:
            self.lbl_audio_quality.setText("ÖNBELLEK")
            self.lbl_audio_quality.show()
        else:
            quality_label = self.backend.get_audio_quality_label(
                track.video_id, low_data=getattr(self, "_active_low_data", self.low_data)
            )
            if quality_label:
                self.lbl_audio_quality.setText(quality_label)
                self.lbl_audio_quality.show()
            else:
                self.lbl_audio_quality.hide()
        self.btn_play.setText("||")
        self._update_cache_button()
        self._sync_progress_timer()
        self._update_progress()
        self._prefetch_next_track()

    def _prefetch_next_track(self) -> None:
        if self.low_data:
            return
        next_idx = self.current_index + 1
        if 0 <= next_idx < len(self.queue):
            next_track = self.queue[next_idx]
            self.backend.prefetch_audio_url(
                next_track.video_id, low_data=self.low_data
            )

    def _on_playback_error(self, err: str, gen: int) -> None:
        if gen != self._play_generation:
            return
        self._buffering = False
        self.lbl_audio_quality.hide()
        self.lbl_artist.setText(f"Hata: {sanitize_error_message(err)}")
        self.btn_play.setText("▶")
        self._sync_progress_timer()

    def _on_similar_loaded(self, similar: list[Track]) -> None:
        self._similar_fetching = False
        existing = {t.video_id for t in self.queue}
        added = [
            t
            for t in similar
            if t.video_id not in existing and not self.store.is_track_blocked(t)
        ][:10]
        if added:
            was_at_end = self.current_index + 1 >= len(self.queue)
            self.queue.extend(added)
            self._render_queue()
            if was_at_end and self.player.is_playing:
                self._prefetch_next_track()

    def _toggle_play(self) -> None:
        if not self.current_track or self._buffering:
            return
        if not self.player.is_playing and not self.player.is_paused:
            self._start_current()
            return
        playing = self.player.toggle_pause()
        self.btn_play.setText("||" if playing else "▶")
        self._sync_progress_timer()

    def _on_track_finished(self) -> None:
        if self._sleep_end_of_track:
            self._trigger_sleep_stop("Uyku zamanlayıcısı: şarkı sonunda durduruldu")
            return
        if self.repeat_mode == "one" and self.current_track is not None:
            self._start_current()
            return
        if self.current_index + 1 < len(self.queue):
            self.current_index += 1
            self._start_current()
            return
        if self.repeat_mode == "all" and self.queue:
            self.current_index = 0
            self._start_current()
            return
        self.btn_play.setText("▶")
        self._sync_progress_timer()

    def _next_track(self) -> None:
        if self.current_index + 1 < len(self.queue):
            self.current_index += 1
            self._start_current()
        elif self.repeat_mode == "all" and self.queue:
            self.current_index = 0
            self._start_current()

    def _prev_track(self) -> None:
        if self.player.position_seconds > 4:
            self.player.seek(0)
        elif self.current_index > 0:
            self.current_index -= 1
            self._start_current()

    def _on_seek(self) -> None:
        track = self.current_track
        if not track or not track.duration_seconds:
            return
        target = (self.slider.value() / 1000.0) * track.duration_seconds
        self.player.seek(target)
        self._update_progress()
        self._sync_progress_timer()

    def _update_progress(self) -> None:
        if not self.player.is_playing or self.isMinimized():
            if self._timer.isActive():
                self._timer.stop()
            track = self.current_track
            if not track:
                return
            pos = self.player.position_seconds
            dur = track.duration_seconds or 0
            self.lbl_pos.setText(Track.format_duration(pos))
            self.lbl_dur.setText(Track.format_duration(dur))
            return
        track = self.current_track
        if not track:
            if self._timer.isActive():
                self._timer.stop()
            return
        pos = self.player.position_seconds
        dur = track.duration_seconds or 0
        self.lbl_pos.setText(Track.format_duration(pos))
        self.lbl_dur.setText(Track.format_duration(dur))
        if not self.slider.isSliderDown() and dur > 0:
            self.slider.setValue(int(min(1.0, pos / dur) * 1000))
        self._check_sponsorblock(pos)

    def changeEvent(self, event) -> None:
        if event.type() == QEvent.WindowStateChange:
            self._sync_progress_timer()
            if not self.isMinimized() and self.player.is_playing:
                self._update_progress()
        super().changeEvent(event)

    def _toggle_radio(self) -> None:
        self.auto_radio = not self.auto_radio
        self.btn_radio.setText("RADYO: ON" if self.auto_radio else "RADYO: OFF")
        self.btn_radio.setProperty("active", "true" if self.auto_radio else "false")
        self.btn_radio.style().unpolish(self.btn_radio)
        self.btn_radio.style().polish(self.btn_radio)

    def _toggle_quality(self) -> None:
        self.low_data = not self.low_data
        self.btn_quality.setText("TASARRUF" if self.low_data else "YÜKSEK SES")
        self.btn_quality.setProperty("active", "true" if self.low_data else "false")
        self.btn_quality.style().unpolish(self.btn_quality)
        self.btn_quality.style().polish(self.btn_quality)

    def _update_loudness_button(self) -> None:
        self.btn_loudness.setText(
            "DENGE: ON" if self.loudness_normalization else "DENGE: OFF"
        )
        self.btn_loudness.setProperty(
            "active", "true" if self.loudness_normalization else "false"
        )
        self.btn_loudness.style().unpolish(self.btn_loudness)
        self.btn_loudness.style().polish(self.btn_loudness)

    def _toggle_loudness_normalization(self) -> None:
        self.loudness_normalization = not self.loudness_normalization
        self.store.set_bool_pref(
            PREF_LOUDNESS_NORMALIZATION_ENABLED, self.loudness_normalization
        )
        self._update_loudness_button()
        cur = self.current_track
        if cur is not None:
            loudness_db = self.backend.get_audio_loudness_db(cur.video_id)
            vol_filter = loudness_db_to_volume_filter(
                loudness_db, enabled=self.loudness_normalization
            )
            self.player.set_volume_filter(vol_filter)

    def _update_repeat_button(self) -> None:
        mode = self.repeat_mode
        if mode == "one":
            self.btn_dock_repeat.setText("↻1")
            self.btn_dock_repeat.setProperty("active", "true")
            self.btn_dock_repeat.setToolTip("Tekrar: Tek (bu şarkı döner)")
        elif mode == "all":
            self.btn_dock_repeat.setText("↻")
            self.btn_dock_repeat.setProperty("active", "true")
            self.btn_dock_repeat.setToolTip("Tekrar: Liste (tüm sıra döner)")
        else:
            self.btn_dock_repeat.setText("↻")
            self.btn_dock_repeat.setProperty("active", "false")
            self.btn_dock_repeat.setToolTip("Tekrar: Kapalı (tıkla: Liste → Tek)")
        self.btn_dock_repeat.style().unpolish(self.btn_dock_repeat)
        self.btn_dock_repeat.style().polish(self.btn_dock_repeat)

    def _cycle_repeat_mode(self) -> None:
        self.repeat_mode = next_repeat_mode(self.repeat_mode)
        self.store.set_pref(PREF_REPEAT_MODE, self.repeat_mode)
        self._update_repeat_button()

    # --- SponsorBlock ---

    def _update_sb_button(self) -> None:
        mode = self.sponsorblock_mode
        if mode == "prompt":
            self.btn_sb.setText("SB: SOR")
            self.btn_sb.setProperty("active", "true")
            self.btn_sb.setToolTip("SponsorBlock: Segmentte Atla çubuğu göster")
        elif mode == "auto":
            self.btn_sb.setText("SB: OTO")
            self.btn_sb.setProperty("active", "true")
            self.btn_sb.setToolTip("SponsorBlock: Segmentleri bir kez otomatik atla")
        else:
            self.btn_sb.setText("SB: KAPALI")
            self.btn_sb.setProperty("active", "false")
            self.btn_sb.setToolTip("SponsorBlock: Kapalı")
        self.btn_sb.style().unpolish(self.btn_sb)
        self.btn_sb.style().polish(self.btn_sb)

    def _cycle_sponsorblock_mode(self) -> None:
        self.sponsorblock_mode = next_sponsorblock_mode(self.sponsorblock_mode)
        self.store.set_pref(PREF_SPONSORBLOCK_MODE, self.sponsorblock_mode)
        self._update_sb_button()
        if self.sponsorblock_mode == "off":
            self._sb_active_segment = None
            self._sb_showing_notice = False
            self.sb_bar.hide()
            return
        cur = self.current_track
        if cur is not None and (
            self._sb_video_id != cur.video_id or not self._sb_segments
        ):
            self._sb_video_id = cur.video_id
            self._fetch_sponsorblock_for_track(cur.video_id)

    def _fetch_sponsorblock_for_track(self, video_id: str) -> None:
        def worker() -> None:
            segs = self.sponsorblock.fetch_segments(video_id)
            self.sb_segments_loaded.emit(video_id, segs)

        threading.Thread(target=worker, daemon=True).start()

    def _on_sb_segments_loaded(self, video_id: str, segments: list) -> None:
        if video_id != self._sb_video_id or self.sponsorblock_mode == "off":
            return
        self._sb_segments = [s for s in segments if isinstance(s, SponsorSegment)]
        if self.player.is_playing:
            self._check_sponsorblock(self.player.position_seconds)

    def _check_sponsorblock(self, position_s: float) -> None:
        if self.sponsorblock_mode == "off":
            if self.sb_bar.isVisible() and not self._sb_showing_notice:
                self.sb_bar.hide()
            return
        track = self.current_track
        if track is None or track.video_id != self._sb_video_id or not self._sb_segments:
            return
        seg = find_active_sponsor_segment(
            self._sb_segments, position_s, self._sb_handled_uuids
        )
        if seg is None:
            if not self._sb_showing_notice:
                self._sb_active_segment = None
                if self.sb_bar.isVisible():
                    self.sb_bar.hide()
            return

        label = sponsor_category_label(seg.category)
        if self.sponsorblock_mode == "auto":
            # Mark handled BEFORE seeking so a tick can never trigger a skip loop.
            self._sb_handled_uuids.add(seg.uuid)
            self._sb_active_segment = None
            self.player.seek(seg.end)
            self._sb_notice_gen += 1
            notice_gen = self._sb_notice_gen
            self._sb_showing_notice = True
            self.lbl_sb_bar.setText(f"{label} atlandı")
            self.btn_sb_skip.hide()
            self.btn_sb_dismiss.show()
            self.sb_bar.show()

            def _hide_notice() -> None:
                if notice_gen == self._sb_notice_gen and self._sb_showing_notice:
                    self._sb_showing_notice = False
                    self.sb_bar.hide()

            QTimer.singleShot(2500, _hide_notice)
            return

        self._sb_showing_notice = False
        self._sb_active_segment = seg
        start_txt = Track.format_duration(int(seg.start))
        end_txt = Track.format_duration(int(seg.end))
        self.lbl_sb_bar.setText(f"{label} ({start_txt} – {end_txt})")
        self.btn_sb_skip.show()
        self.btn_sb_dismiss.show()
        self.sb_bar.show()

    def _skip_active_sponsor_segment(self) -> None:
        seg = self._sb_active_segment
        if seg is None:
            self.sb_bar.hide()
            return
        self._sb_handled_uuids.add(seg.uuid)
        self._sb_active_segment = None
        self._sb_showing_notice = False
        self.sb_bar.hide()
        self.player.seek(seg.end)
        self._update_progress()

    def _dismiss_active_sponsor_segment(self) -> None:
        seg = self._sb_active_segment
        if seg is not None:
            self._sb_handled_uuids.add(seg.uuid)
        self._sb_active_segment = None
        self._sb_showing_notice = False
        self.sb_bar.hide()

    # --- Offline Audio Cache ---

    def _update_cache_button(self) -> None:
        track = self.current_track
        if track is None:
            self.btn_dock_cache.setText("↓")
            self.btn_dock_cache.setEnabled(False)
            self.btn_dock_cache.setProperty("active", "false")
            self.btn_dock_cache.setToolTip("Çevrimdışı önbelleğe indir")
            self.lbl_cache_status.hide()
        elif track.video_id in self._cache_downloading_ids:
            self.btn_dock_cache.setText("...")
            self.btn_dock_cache.setEnabled(False)
            self.btn_dock_cache.setProperty("active", "false")
            self.btn_dock_cache.setToolTip("Önbelleğe indiriliyor...")
            self.lbl_cache_status.setText("İndiriliyor...")
            self.lbl_cache_status.show()
        elif self.audio_cache.has_cached(track.video_id):
            self.btn_dock_cache.setText("✓")
            self.btn_dock_cache.setEnabled(True)
            self.btn_dock_cache.setProperty("active", "true")
            self.btn_dock_cache.setToolTip("Önbellekte — tıkla: sil")
            self.lbl_cache_status.setText("Önbellekte")
            self.lbl_cache_status.show()
        else:
            self.btn_dock_cache.setText("↓")
            self.btn_dock_cache.setEnabled(True)
            self.btn_dock_cache.setProperty("active", "false")
            self.btn_dock_cache.setToolTip("Çevrimdışı önbelleğe indir")
            self.lbl_cache_status.hide()
        self.btn_dock_cache.style().unpolish(self.btn_dock_cache)
        self.btn_dock_cache.style().polish(self.btn_dock_cache)

    def _on_dock_cache_clicked(self) -> None:
        track = self.current_track
        if track is None:
            return
        if self.audio_cache.has_cached(track.video_id):
            if _ask_plain_question(
                self,
                "Önbellekten Sil",
                f"'{track.title}' çevrimdışı önbellekten silinsin mi?",
            ):
                self.audio_cache.remove(track.video_id)
                self._update_cache_button()
            return
        self._download_track_to_cache(track)

    def _download_track_to_cache(self, track: Track) -> None:
        if self.audio_cache.max_mb <= 0:
            _show_plain_warning(
                self,
                "Önbellek Kapalı",
                "Çevrimdışı önbellek limiti 0 MB. Önbellek yöneticisinden bir limit seçin.",
            )
            return
        if track.video_id in self._cache_downloading_ids:
            return
        self._cache_downloading_ids.add(track.video_id)
        self._update_cache_button()
        low_data = self.low_data

        def worker() -> None:
            try:
                url = self.backend.resolve_audio_url(track.video_id, low_data=low_data)
                ua = user_agent_for_stream_url(url)
                self.audio_cache.download_track(track.video_id, url, user_agent=ua)
                self.cache_download_done.emit(track.video_id, True, "Önbellekte")
            except Exception as exc:
                self.cache_download_done.emit(
                    track.video_id, False, sanitize_error_message(exc)
                )

        threading.Thread(target=worker, daemon=True).start()

    def _on_cache_download_done(self, video_id: str, ok: bool, msg: str) -> None:
        self._cache_downloading_ids.discard(video_id)
        self._update_cache_button()
        cur = self.current_track
        if not ok and cur is not None and cur.video_id == video_id:
            self.lbl_cache_status.setText(f"Önbellek hatası: {sanitize_error_message(msg, 60)}")
            self.lbl_cache_status.show()

    def _show_cache_dialog(self) -> None:
        dlg = QDialog(self)
        dlg.setWindowTitle("Çevrimdışı Önbellek")
        dlg.resize(440, 260)
        dlg.setStyleSheet("QDialog { background-color: #000000; color: #ECEFF1; }")

        lay = QVBoxLayout(dlg)
        lay.setContentsMargins(14, 12, 14, 12)
        lay.setSpacing(10)

        lbl_head = QLabel("Çevrimdışı Ses Önbelleği")
        lbl_head.setTextFormat(Qt.PlainText)
        lbl_head.setStyleSheet(
            "color: #00FF66; font-family: Consolas; font-weight: bold; font-size: 13px;"
        )
        lay.addWidget(lbl_head)

        lbl_stats = QLabel("")
        lbl_stats.setTextFormat(Qt.PlainText)
        lbl_stats.setStyleSheet("color: #ECEFF1; font-family: Consolas; font-size: 11.5px;")
        lay.addWidget(lbl_stats)

        lbl_path = QLabel(f"Klasör: {self.audio_cache.cache_dir}")
        lbl_path.setTextFormat(Qt.PlainText)
        lbl_path.setWordWrap(True)
        lbl_path.setStyleSheet("color: #78828A; font-family: Consolas; font-size: 10px;")
        lay.addWidget(lbl_path)

        lbl_lim = QLabel("Maksimum Önbellek Limiti:")
        lbl_lim.setTextFormat(Qt.PlainText)
        lbl_lim.setStyleSheet("color: #9BA7B4; font-size: 11px;")
        lay.addWidget(lbl_lim)

        lim_row = QHBoxLayout()
        lim_row.setSpacing(6)
        limit_btns: dict[int, QPushButton] = {}

        def _refresh_stats() -> None:
            st = self.audio_cache.get_stats()
            used_mb = st["total_bytes"] / (1024 * 1024)
            lim_mb = st["max_mb"]
            lim_txt = "Kapalı (0 MB)" if lim_mb <= 0 else f"{lim_mb} MB"
            lbl_stats.setText(
                f"Dosya: {st['file_count']}   Boyut: {used_mb:.1f} MB / {lim_txt}"
            )
            for opt_mb, b in limit_btns.items():
                b.setProperty("active", "true" if opt_mb == lim_mb else "false")
                b.style().unpolish(b)
                b.style().polish(b)

        def _set_limit(mb: int) -> None:
            saved = self.audio_cache.set_max_mb(mb)
            self.store.set_pref(PREF_AUDIO_CACHE_MAX_MB, str(saved))
            _refresh_stats()
            self._update_cache_button()

        for opt in AUDIO_CACHE_LIMIT_OPTIONS_MB:
            text = "Kapalı" if opt == 0 else f"{opt} MB"
            btn = QPushButton(text)
            btn.clicked.connect(lambda _, m=opt: _set_limit(m))
            limit_btns[opt] = btn
            lim_row.addWidget(btn)
        lay.addLayout(lim_row)

        lay.addStretch()

        bottom_row = QHBoxLayout()
        btn_clear = QPushButton("Önbelleği Temizle")
        btn_clear.setStyleSheet("color: #FF5C5C; border: 1px solid #3A1E1E;")

        def _do_clear() -> None:
            if _ask_plain_question(
                dlg,
                "Önbelleği Temizle",
                "Tüm çevrimdışı ses önbelleği silinsin mi?",
            ):
                self.audio_cache.clear()
                _refresh_stats()
                self._update_cache_button()

        btn_clear.clicked.connect(_do_clear)
        btn_close = QPushButton("Kapat")
        btn_close.clicked.connect(dlg.accept)
        bottom_row.addWidget(btn_clear)
        bottom_row.addStretch()
        bottom_row.addWidget(btn_close)
        lay.addLayout(bottom_row)

        _refresh_stats()
        dlg.exec_()

    # --- LRCLIB Synced Lyrics (on-demand only) ---

    def _show_lyrics_dialog(self) -> _LyricsDialog:
        dlg = _LyricsDialog(
            parent=self,
            track=self.current_track,
            lyrics_client=self.lyrics_client,
            get_position_s=lambda: self.player.position_seconds,
            on_seek_s=lambda s: self.player.seek(s),
        )
        dlg.exec_()
        return dlg

    def _update_sleep_button(self) -> None:
        if self._sleep_end_of_track:
            label = "⏱ Son"
            active = "true"
            tip = "Uyku zamanlayıcısı: Şarkı sonunda dur"
        elif self._sleep_deadline_mono is not None:
            rem_secs = max(0.0, self._sleep_deadline_mono - time.monotonic())
            rem_mins = max(1, int(math.ceil(rem_secs / 60.0)))
            label = f"⏱ {rem_mins}d"
            active = "true"
            tip = f"Uyku zamanlayıcısı: {rem_mins} dk kaldı"
        else:
            label = "⏱"
            active = "false"
            tip = "Uyku zamanlayıcısı"
        if label != self._sleep_last_label or self.btn_dock_sleep.property("active") != active:
            self._sleep_last_label = label
            self.btn_dock_sleep.setText(label)
            self.btn_dock_sleep.setProperty("active", active)
            self.btn_dock_sleep.setToolTip(tip)
            self.btn_dock_sleep.style().unpolish(self.btn_dock_sleep)
            self.btn_dock_sleep.style().polish(self.btn_dock_sleep)

    def _show_sleep_menu(self) -> None:
        menu = QMenu(self)
        minute_actions = {}
        for mins in (15, 30, 45, 60):
            minute_actions[menu.addAction(f"{mins} dk")] = mins
        act_end = menu.addAction("Şarkı Sonunda Dur")
        menu.addSeparator()
        act_cancel = menu.addAction("İptal")
        act_cancel.setEnabled(
            self._sleep_end_of_track or self._sleep_deadline_mono is not None
        )
        chosen = menu.exec_(
            self.btn_dock_sleep.mapToGlobal(self.btn_dock_sleep.rect().topLeft())
        )
        if chosen is None:
            return
        if chosen in minute_actions:
            self._set_sleep_minutes(minute_actions[chosen])
        elif chosen == act_end:
            self._set_sleep_end_of_track()
        elif chosen == act_cancel:
            self._cancel_sleep_timer()

    def _set_sleep_minutes(self, minutes: int) -> None:
        self._sleep_end_of_track = False
        self._sleep_deadline_mono = time.monotonic() + (max(1, minutes) * 60.0)
        if not self._sleep_timer.isActive():
            self._sleep_timer.start(1000)
        self._update_sleep_button()

    def _set_sleep_end_of_track(self) -> None:
        self._sleep_deadline_mono = None
        if self._sleep_timer.isActive():
            self._sleep_timer.stop()
        self._sleep_end_of_track = True
        self._update_sleep_button()

    def _cancel_sleep_timer(self, update_ui: bool = True) -> None:
        self._sleep_deadline_mono = None
        self._sleep_end_of_track = False
        if self._sleep_timer.isActive():
            self._sleep_timer.stop()
        if update_ui:
            self._update_sleep_button()

    def _on_sleep_tick(self) -> None:
        if self._sleep_deadline_mono is None:
            if self._sleep_timer.isActive():
                self._sleep_timer.stop()
            return
        if time.monotonic() >= self._sleep_deadline_mono:
            self._trigger_sleep_stop("Uyku zamanlayıcısı: durduruldu")
            return
        self._update_sleep_button()

    def _trigger_sleep_stop(self, message: str) -> None:
        self._cancel_sleep_timer(update_ui=True)
        self._play_generation += 1
        self._buffering = False
        self.player.stop()
        self.lbl_audio_quality.hide()
        self.lbl_artist.setText(message)
        self.btn_play.setText("▶")
        self._sync_progress_timer()

    def _check_local_backup_restore(self) -> None:
        if self.store.is_library_empty() and self.store.has_local_backup():
            self.backup_bar.show()

    def _restore_backup_from_banner(self) -> None:
        try:
            restored = self.store.restore_local_backup()
            self.backup_bar.hide()
            self._on_sync_received()
            msg = QMessageBox(self)
            msg.setIcon(QMessageBox.Information)
            msg.setWindowTitle("Yedek Geri Yüklendi")
            msg.setTextFormat(Qt.PlainText)
            msg.setText(
                f"Yerel yedekten {restored} öğe geri yüklendi "
                "(takip/engelli sanatçılar, favoriler ve listeler)."
            )
            msg.exec_()
        except Exception as exc:
            _show_plain_warning(self, "Geri Yükleme Hatası", str(exc))

    def _on_sync_received(self) -> None:
        if not self.store.is_library_empty():
            self.backup_bar.hide()
        self._render_discover()
        self._refresh_artists_ui()
        self._render_playlists_overview()
        self._render_queue()
        self._update_artist_action_buttons()
        self._update_followed_latest_action_buttons()
        self._update_playlist_action_buttons()

    def _show_sync_dialog(self) -> None:
        lan_error: str | None = None
        try:
            self.sync_server.start_lan_server()
        except OSError as exc:
            lan_error = str(exc)

        ip = get_local_lan_ip()
        addr = f"{ip}:{self.sync_server.port}"
        token_state = {"has_token": has_github_token(self.store)}
        g_status = get_google_sync_status()

        dlg = QDialog(self)
        dlg.setWindowTitle("Telefon ↔ PC Senkronizasyon")
        dlg.setMinimumWidth(460)
        lay = QVBoxLayout(dlg)
        lay.setSpacing(8)

        # 1. Google Account Secure Sync (drive.appdata + PKCE + DPAPI + optional E2E)
        lbl_google = QLabel("1. GOOGLE HESABI İLE EŞİTLE (GÜVENLİ)")
        lbl_google.setStyleSheet(
            "font-family: Consolas; color: #00FF66; font-weight: bold; font-size: 12px;"
        )
        lay.addWidget(lbl_google)

        shield_box = QFrame()
        shield_box.setStyleSheet(
            "QFrame { background-color: #05120A; border: 1px solid #0E3A20; border-radius: 8px; }"
        )
        shield_lay = QVBoxLayout(shield_box)
        shield_lay.setContentsMargins(10, 8, 10, 8)
        shield_lay.setSpacing(3)
        lbl_shield = QLabel(
            "🛡️ Güvenlik: Yalnızca gizli 'drive.appdata' uygulama alanı istenir.\n"
            "Drive dosyalarınıza, Gmail veya YouTube hesabınıza ASLA erişilmez.\n"
            "Oturum anahtarları Windows DPAPI ile şifrelenerek saklanır (PKCE S256)."
        )
        lbl_shield.setWordWrap(True)
        lbl_shield.setStyleSheet("border: none; color: #9FD8B4; font-size: 11px;")
        shield_lay.addWidget(lbl_shield)
        lay.addWidget(shield_box)

        lbl_g_state = QLabel("")
        lbl_g_state.setTextFormat(Qt.PlainText)
        lbl_g_state.setWordWrap(True)
        lbl_g_state.setStyleSheet("color: #ECEFF1; font-size: 11.5px; font-weight: bold;")
        lay.addWidget(lbl_g_state)

        g_client_input = QLineEdit(g_status.client_id or "")
        g_client_input.setPlaceholderText(
            "Google OAuth Desktop Client ID (örn: 123456-...apps.googleusercontent.com)"
        )
        lay.addWidget(g_client_input)

        g_secret_row = QHBoxLayout()
        g_secret_input = QLineEdit()
        g_secret_input.setEchoMode(QLineEdit.Password)
        g_secret_input.setPlaceholderText(
            "Client Secret (isteğe bağlı — kayıtlıysa boş bırakın)"
            if g_status.has_client_secret
            else "Client Secret (isteğe bağlı)"
        )
        g_pass_input = QLineEdit()
        g_pass_input.setEchoMode(QLineEdit.Password)
        g_pass_input.setPlaceholderText(
            "Uçtan uca parola (kayıtlı — değiştirmek için girin)"
            if g_status.has_passphrase
            else "Uçtan uca şifreleme parolası (isteğe bağlı)"
        )
        g_secret_row.addWidget(g_secret_input, 1)
        g_secret_row.addWidget(g_pass_input, 1)
        lay.addLayout(g_secret_row)

        lbl_g_msg = QLabel("")
        lbl_g_msg.setTextFormat(Qt.PlainText)
        lbl_g_msg.setWordWrap(True)
        lbl_g_msg.setStyleSheet("color: #00FF66; font-size: 11.5px;")
        lay.addWidget(lbl_g_msg)

        g_btn_row = QHBoxLayout()
        btn_g_connect = QPushButton("Google ile Güvenli Bağlan")
        btn_g_connect.setProperty("active", "true")
        btn_g_sync = QPushButton("Şimdi Eşitle")
        btn_g_sync.setProperty("active", "true")
        btn_g_disconnect = QPushButton("Bağlantıyı Kes & İptal Et")
        btn_g_disconnect.setStyleSheet(
            "color: #FF6B6B; border: 1px solid #3A1C1C;"
        )
        g_btn_row.addWidget(btn_g_connect)
        g_btn_row.addWidget(btn_g_sync)
        g_btn_row.addWidget(btn_g_disconnect)
        lay.addLayout(g_btn_row)

        g_signals = _GoogleSyncDialogSignals(dlg)

        def refresh_google_ui(st) -> None:
            if st.is_connected:
                email_txt = st.account_email or "Google Hesabı"
                last_txt = (
                    f" • Son eşitleme: {st.last_synced_at.strftime('%d.%m.%Y %H:%M')}"
                    if st.last_synced_at
                    else ""
                )
                enc_txt = " • 🔒 Uçtan uca şifreli" if st.has_passphrase else ""
                lbl_g_state.setText(f"● Bağlı: {email_txt}{enc_txt}{last_txt}")
                lbl_g_state.setStyleSheet(
                    "color: #00FF66; font-size: 11.5px; font-weight: bold;"
                )
            else:
                lbl_g_state.setText("○ Bağlı değil — Google Cloud Masaüstü Client ID girip bağlanın")
                lbl_g_state.setStyleSheet("color: #9BA7B4; font-size: 11.5px;")
            btn_g_sync.setEnabled(st.is_connected)
            btn_g_disconnect.setEnabled(st.is_connected)

        def set_google_busy(busy: bool) -> None:
            btn_g_connect.setEnabled(not busy)
            if busy:
                btn_g_sync.setEnabled(False)
                btn_g_disconnect.setEnabled(False)
            else:
                refresh_google_ui(get_google_sync_status())

        def on_g_connected(st) -> None:
            set_google_busy(False)
            refresh_google_ui(st)
            lbl_g_msg.setStyleSheet("color: #00FF66; font-size: 11.5px;")
            lbl_g_msg.setText(
                f"✓ Bağlandı: {st.account_email or 'Google Hesabı'} (drive.appdata)"
            )

        def on_g_synced(res) -> None:
            set_google_busy(False)
            refresh_google_ui(get_google_sync_status())
            self._on_sync_received()
            lbl_g_msg.setStyleSheet("color: #00FF66; font-size: 11.5px;")
            lbl_g_msg.setText(f"✓ {res.summary}")

        def on_g_disconnected() -> None:
            set_google_busy(False)
            g_client_input.clear()
            g_secret_input.clear()
            g_pass_input.clear()
            refresh_google_ui(get_google_sync_status())
            lbl_g_msg.setStyleSheet("color: #9BA7B4; font-size: 11.5px;")
            lbl_g_msg.setText("✓ Google yetkisi iptal edildi ve yerel şifreli kasa temizlendi.")

        def on_g_error(err: str) -> None:
            set_google_busy(False)
            lbl_g_msg.setStyleSheet("color: #FF6B6B; font-size: 11.5px;")
            lbl_g_msg.setText(f"Hata: {err}")

        g_signals.connected.connect(on_g_connected)
        g_signals.synced.connect(on_g_synced)
        g_signals.disconnected.connect(on_g_disconnected)
        g_signals.error.connect(on_g_error)
        refresh_google_ui(g_status)

        def do_google_connect() -> None:
            cid = g_client_input.text().strip()
            if not cid:
                lbl_g_msg.setStyleSheet("color: #FF6B6B; font-size: 11.5px;")
                lbl_g_msg.setText("Lütfen Google OAuth Client ID girin.")
                return
            csec = g_secret_input.text().strip() or None
            pp = g_pass_input.text() or None
            set_google_busy(True)
            lbl_g_msg.setStyleSheet("color: #00FF66; font-size: 11.5px;")
            lbl_g_msg.setText("Tarayıcıda Google girişi bekleniyor...")

            def worker() -> None:
                try:
                    st = connect_google_sync(
                        client_id=cid,
                        client_secret=csec,
                        passphrase=pp,
                    )
                    g_signals.connected.emit(st)
                except Exception as exc:
                    g_signals.error.emit(str(exc))

            threading.Thread(target=worker, daemon=True).start()

        def do_google_sync() -> None:
            set_google_busy(True)
            lbl_g_msg.setStyleSheet("color: #00FF66; font-size: 11.5px;")
            lbl_g_msg.setText("Google appDataFolder eşitleniyor...")

            def worker() -> None:
                try:
                    res = sync_with_google(self.store)
                    g_signals.synced.emit(res)
                except Exception as exc:
                    g_signals.error.emit(str(exc))

            threading.Thread(target=worker, daemon=True).start()

        def do_google_disconnect() -> None:
            reply = QMessageBox.question(
                dlg,
                "Google Bağlantısını Kes",
                "Google erişim yetkisi iptal edilecek ve yerel DPAPI kasasındaki "
                "tüm oturum anahtarları silinecek. Devam edilsin mi?",
                QMessageBox.Yes | QMessageBox.No,
                QMessageBox.No,
            )
            if reply != QMessageBox.Yes:
                return
            set_google_busy(True)
            lbl_g_msg.setStyleSheet("color: #9BA7B4; font-size: 11.5px;")
            lbl_g_msg.setText("Yetki iptal ediliyor...")

            def worker() -> None:
                try:
                    disconnect_google_sync()
                    g_signals.disconnected.emit()
                except Exception as exc:
                    g_signals.error.emit(str(exc))

            threading.Thread(target=worker, daemon=True).start()

        btn_g_connect.clicked.connect(do_google_connect)
        btn_g_sync.clicked.connect(do_google_sync)
        btn_g_disconnect.clicked.connect(do_google_disconnect)

        sep0 = QFrame()
        sep0.setFrameShape(QFrame.HLine)
        sep0.setStyleSheet("color: #1E2428;")
        lay.addWidget(sep0)

        lbl_cloud = QLabel("2. ALTERNATİF BULUT (GitHub Gizli Gist)")
        lbl_cloud.setStyleSheet(
            "font-family: Consolas; color: #ECEFF1; font-weight: bold; font-size: 11.5px;"
        )
        lay.addWidget(lbl_cloud)

        lbl_cloud_desc = QLabel(
            "Sadece 'gist' yetkili GitHub Token ile alternatif bulut eşitleme:"
        )
        lbl_cloud_desc.setWordWrap(True)
        lbl_cloud_desc.setStyleSheet("color: #78828A; font-size: 11.5px;")
        lay.addWidget(lbl_cloud_desc)

        tok_input = QLineEdit()
        tok_input.setEchoMode(QLineEdit.Password)
        tok_input.setPlaceholderText(
            "ghp_... (DPAPI kasasında kayıtlı — değiştirmek için girin)"
            if token_state["has_token"]
            else "ghp_... (GitHub Token)"
        )
        lay.addWidget(tok_input)

        lbl_cloud_status = QLabel("")
        lbl_cloud_status.setTextFormat(Qt.PlainText)
        lbl_cloud_status.setWordWrap(True)
        lbl_cloud_status.setStyleSheet("color: #00FF66; font-size: 11.5px;")
        lay.addWidget(lbl_cloud_status)

        btn_cloud = QPushButton("GitHub Gist Eşitle")

        def do_cloud_sync() -> None:
            tok = tok_input.text().strip()
            if not tok and token_state["has_token"]:
                tok = get_github_token(self.store) or ""
            if not tok:
                lbl_cloud_status.setText("Lütfen GitHub Token girin.")
                return
            btn_cloud.setEnabled(False)
            lbl_cloud_status.setText("Eşitleniyor...")
            QApplication.processEvents()
            try:
                msg = sync_with_github_gist(self.store, tok)
                token_state["has_token"] = True
                tok_input.clear()
                tok_input.setPlaceholderText(
                    "ghp_... (DPAPI kasasında kayıtlı — değiştirmek için girin)"
                )
                self._on_sync_received()
                lbl_cloud_status.setText(f"✓ {msg}")
            except Exception as exc:
                lbl_cloud_status.setText(f"Hata: {exc}")
            finally:
                btn_cloud.setEnabled(True)

        btn_cloud.clicked.connect(do_cloud_sync)
        lay.addWidget(btn_cloud)

        sep = QFrame()
        sep.setFrameShape(QFrame.HLine)
        sep.setStyleSheet("color: #1E2428;")
        lay.addWidget(sep)

        lbl_lan = QLabel("3. AYNI WI-FI (Yerel Ağ)")
        lbl_lan.setStyleSheet(
            "font-family: Consolas; color: #ECEFF1; font-weight: bold; font-size: 11.5px;"
        )
        lay.addWidget(lbl_lan)

        lbl_lan_warn = QLabel(
            "⚠ Yalnızca güvendiğiniz özel Wi-Fi ağları içindir (şifresiz HTTP). "
            "Sunucu yalnızca bu pencere açıkken çalışır ve kapatıldığında durur."
        )
        lbl_lan_warn.setTextFormat(Qt.PlainText)
        lbl_lan_warn.setWordWrap(True)
        lbl_lan_warn.setStyleSheet("color: #F5B041; font-size: 11px;")
        lay.addWidget(lbl_lan_warn)

        lbl_lan_info = QLabel(
            f"Yerel ağ sunucusu başlatılamadı: {lan_error}"
            if lan_error
            else (
                f"Telefonda SYNC -> Wi-Fi ile Eşitle:\n"
                f"Adres: {addr}   |   PIN: {self.sync_server.pin}"
            )
        )
        lbl_lan_info.setTextFormat(Qt.PlainText)
        lbl_lan_info.setWordWrap(True)
        lbl_lan_info.setStyleSheet("font-family: Consolas; color: #78828A; font-size: 12px;")
        lay.addWidget(lbl_lan_info)

        backup_box = QFrame()
        backup_box.setStyleSheet(
            "QFrame { background-color: #05120A; border: 1px solid #0E3A20; border-radius: 8px; }"
        )
        backup_lay = QVBoxLayout(backup_box)
        backup_lay.setContentsMargins(10, 8, 10, 8)
        backup_lay.setSpacing(4)
        lbl_backup_note = QLabel(
            "💾 Otomatik Yerel Yedek: Kütüphaneniz (takip edilen/engellenen sanatçılar, "
            "favoriler, listeler) her değişiklikte './data/ytm_terminal.db' ve "
            "'./data/backups/ytm_library_backup.json' konumlarına otomatik yedeklenir.\n"
            "'.exe' güncellemeleri './data/' klasörüne dokunmaz; verileriniz korunur. "
            "(Token veya şifre içermez.)"
        )
        lbl_backup_note.setTextFormat(Qt.PlainText)
        lbl_backup_note.setWordWrap(True)
        lbl_backup_note.setStyleSheet("border: none; color: #9FD8B4; font-size: 11px;")
        backup_lay.addWidget(lbl_backup_note)
        lay.addWidget(backup_box)

        file_row = QHBoxLayout()
        btn_export = QPushButton("JSON Dışa Aktar")
        btn_import = QPushButton("JSON İçe Aktar")
        btn_close = QPushButton("Kapat")
        file_row.addWidget(btn_export)
        file_row.addWidget(btn_import)
        file_row.addWidget(btn_close)
        lay.addLayout(file_row)

        def do_export() -> None:
            path, _ = QFileDialog.getSaveFileName(
                dlg, "Yedek Kaydet", "ytm_sync.json", "JSON (*.json)"
            )
            if path:
                with open(path, "w", encoding="utf-8") as f:
                    json.dump(
                        self.store.export_sync_snapshot(),
                        f,
                        ensure_ascii=False,
                        indent=2,
                    )

        def do_import() -> None:
            path, _ = QFileDialog.getOpenFileName(
                dlg, "Yedek Yükle", "", "JSON (*.json)"
            )
            if path:
                try:
                    file_size = Path(path).stat().st_size
                    if file_size > _MAX_LOCAL_IMPORT_BYTES:
                        raise ValueError("JSON yedek dosyası çok büyük (maksimum 5 MiB).")
                    with open(path, "r", encoding="utf-8") as f:
                        data = json.load(f)
                    if not isinstance(data, dict):
                        raise ValueError("Geçersiz yedek dosyası")
                    self.store.merge_sync_snapshot(data)
                    self._on_sync_received()
                    lbl_cloud_status.setText("✓ JSON içe aktarıldı")
                except Exception as exc:
                    _show_plain_warning(dlg, "İçe Aktarma Hatası", str(exc))

        btn_export.clicked.connect(do_export)
        btn_import.clicked.connect(do_import)
        btn_close.clicked.connect(dlg.accept)
        try:
            dlg.exec_()
        finally:
            self.sync_server.stop_lan_server()

    def _cleanup_staged_update(self) -> None:
        if self._staged_update is not None and not self._update_applying:
            _, stage_dir, _, _ = self._staged_update
            shutil.rmtree(stage_dir, ignore_errors=True)
            self._staged_update = None

    def _maybe_auto_check_update(self) -> None:
        if not should_auto_check_update(self.store):
            return
        repo = get_effective_update_repo(self.store)
        record_update_check(self.store)

        def worker() -> None:
            try:
                info = check_latest_github_release(repo)
            except Exception:
                return
            if (
                info.get("has_update")
                and info.get("download_url")
                and info.get("sha256")
            ):
                self.auto_update_found.emit(info)

        threading.Thread(target=worker, daemon=True).start()

    def _on_auto_update_found(self, info: dict) -> None:
        tag = str(info.get("tag_name") or info.get("latest_version") or "")
        latest = str(info.get("latest_version") or tag.lstrip("vV"))
        if not info.get("has_update") or not info.get("download_url") or not info.get("sha256"):
            return
        self._pending_update_info = info
        if self._update_dismissed_tag and self._update_dismissed_tag == tag:
            return
        if self._staged_update is not None and self._staged_update[0] == latest:
            self.lbl_update_bar.setText(f"Yeni sürüm hazır: v{latest} (doğrulandı)")
            self.btn_update_bar_action.setText("Yeniden Başlat & Güncelle")
            self.btn_update_bar_action.setEnabled(True)
            self.update_bar.show()
            return
        self.lbl_update_bar.setText(f"Yeni sürüm hazır: v{latest}")
        self.btn_update_bar_action.setText("İndir & Güncelle")
        self.btn_update_bar_action.setEnabled(True)
        self.update_bar.show()
        self.btn_update.setText(f"● v{latest}")

        auto_dl = self.store.get_bool_pref(PREF_AUTO_UPDATE_DOWNLOAD, default=True)
        if auto_dl and getattr(sys, "frozen", False) and not self._update_downloading:
            self._start_background_update_download(info, apply_when_ready=False)

    def _start_background_update_download(
        self, info: dict, *, apply_when_ready: bool = False
    ) -> None:
        dl_url = info.get("download_url")
        expected_sha = info.get("sha256")
        latest = str(info.get("latest_version") or "")
        if not dl_url or not expected_sha or self._update_downloading:
            return
        self._update_downloading = True
        self.btn_update_bar_action.setEnabled(False)
        self.btn_update_bar_action.setText("İndiriliyor...")
        self.lbl_update_bar.setText(f"v{latest} indiriliyor (%0) — SHA-256")
        self.update_bar.show()

        def worker() -> None:
            try:
                stage_dir, tmp_exe, norm_sha = download_and_verify_windows_update(
                    dl_url,
                    progress_cb=lambda p: self.auto_update_progress.emit(
                        int(p * 100), latest
                    ),
                    expected_sha256=expected_sha,
                )
                self.auto_update_ready.emit(latest, stage_dir, tmp_exe, norm_sha or "")
            except Exception as exc:
                self.auto_update_error.emit(str(exc))

        self._apply_after_download = apply_when_ready
        threading.Thread(target=worker, daemon=True).start()

    def _on_auto_update_progress(self, pct: int, latest: str) -> None:
        self.lbl_update_bar.setText(f"v{latest} indiriliyor (%{pct}) — SHA-256")

    def _on_auto_update_ready(
        self, latest: str, stage_dir, tmp_exe, norm_sha: str
    ) -> None:
        self._update_downloading = False
        self._cleanup_staged_update()
        self._staged_update = (latest, Path(stage_dir), Path(tmp_exe), norm_sha)
        self.lbl_update_bar.setText(f"Yeni sürüm hazır: v{latest} (SHA-256 doğrulandı)")
        self.btn_update_bar_action.setText("Yeniden Başlat & Güncelle")
        self.btn_update_bar_action.setEnabled(True)
        self.update_bar.show()
        self.btn_update.setText(f"● v{latest}")
        if getattr(self, "_apply_after_download", False):
            self._apply_after_download = False
            self._apply_staged_update_and_close()

    def _on_auto_update_error(self, err: str) -> None:
        self._update_downloading = False
        self._apply_after_download = False
        self.lbl_update_bar.setText(f"Güncelleme hatası: {err}")
        self.btn_update_bar_action.setText("İndir & Güncelle")
        self.btn_update_bar_action.setEnabled(bool(self._pending_update_info))

    def _apply_staged_update_and_close(self) -> None:
        if self._staged_update is None:
            return
        _, stage_dir, tmp_exe, norm_sha = self._staged_update
        try:
            apply_staged_windows_update(
                stage_dir,
                tmp_exe,
                expected_sha256=norm_sha,
            )
            self._update_applying = True
            self.close()
        except Exception as exc:
            _show_plain_warning(self, "Güncelleme Hatası", str(exc))

    def _on_update_bar_action(self) -> None:
        if self._staged_update is not None:
            self._apply_staged_update_and_close()
            return
        info = self._pending_update_info
        if not info:
            self._show_update_dialog()
            return
        if not getattr(sys, "frozen", False):
            self._show_update_dialog()
            return
        self._start_background_update_download(info, apply_when_ready=True)

    def _dismiss_update_bar(self) -> None:
        if self._pending_update_info:
            self._update_dismissed_tag = str(
                self._pending_update_info.get("tag_name")
                or self._pending_update_info.get("latest_version")
                or ""
            )
        self.update_bar.hide()

    def _show_update_dialog(self) -> None:
        effective_repo = get_effective_update_repo(self.store)
        dlg = QDialog(self)
        dlg.setWindowTitle("Uygulama Güncellemesi")
        dlg.setMinimumWidth(440)
        lay = QVBoxLayout(dlg)
        lay.setSpacing(8)

        lbl_ver = QLabel(f"Mevcut Sürüm: v{APP_VERSION}")
        lbl_ver.setTextFormat(Qt.PlainText)
        lbl_ver.setStyleSheet(
            "font-family: Consolas; color: #00FF66; font-weight: bold; font-size: 12px;"
        )
        lay.addWidget(lbl_ver)

        lbl_active_repo = QLabel(f"GitHub Kaynağı: {effective_repo}")
        lbl_active_repo.setTextFormat(Qt.PlainText)
        lbl_active_repo.setStyleSheet("color: #78828A; font-size: 11px;")
        lay.addWidget(lbl_active_repo)

        chk_auto = QCheckBox("Otomatik güncelleme kontrolü (6 saatte bir)")
        chk_auto.setChecked(
            self.store.get_bool_pref(PREF_AUTO_UPDATE_ENABLED, default=True)
        )
        chk_auto.setStyleSheet("color: #ECEFF1; font-size: 11.5px;")
        chk_auto.toggled.connect(
            lambda v: self.store.set_bool_pref(PREF_AUTO_UPDATE_ENABLED, bool(v))
        )
        lay.addWidget(chk_auto)

        chk_auto_dl = QCheckBox("Otomatik İndir & Hazırla (SHA-256 doğrulamalı)")
        chk_auto_dl.setChecked(
            self.store.get_bool_pref(PREF_AUTO_UPDATE_DOWNLOAD, default=True)
        )
        chk_auto_dl.setStyleSheet("color: #ECEFF1; font-size: 11.5px;")
        chk_auto_dl.toggled.connect(
            lambda v: self.store.set_bool_pref(PREF_AUTO_UPDATE_DOWNLOAD, bool(v))
        )
        lay.addWidget(chk_auto_dl)

        # Collapsible Advanced repo override section
        btn_adv = QPushButton("▸ Gelişmiş (Depo Ayarı)")
        btn_adv.setStyleSheet(
            "text-align: left; color: #78828A; font-size: 11px; padding: 4px 8px;"
        )
        lay.addWidget(btn_adv)

        adv_box = QWidget()
        adv_lay = QHBoxLayout(adv_box)
        adv_lay.setContentsMargins(0, 0, 0, 0)
        adv_lay.setSpacing(6)
        repo_input = QLineEdit(effective_repo)
        repo_input.setPlaceholderText(DEFAULT_GITHUB_REPO)
        btn_reset_repo = QPushButton("Varsayılan")
        btn_reset_repo.clicked.connect(lambda: repo_input.setText(DEFAULT_GITHUB_REPO))
        adv_lay.addWidget(repo_input, 1)
        adv_lay.addWidget(btn_reset_repo)
        adv_box.hide()
        lay.addWidget(adv_box)

        def toggle_adv() -> None:
            show = adv_box.isHidden()
            adv_box.setVisible(show)
            btn_adv.setText(
                "▾ Gelişmiş (Depo Ayarı)" if show else "▸ Gelişmiş (Depo Ayarı)"
            )

        btn_adv.clicked.connect(toggle_adv)

        top_action_row = QHBoxLayout()
        btn_check = QPushButton("Şimdi Kontrol Et")
        btn_check.setProperty("active", "true")
        top_action_row.addWidget(btn_check)
        top_action_row.addStretch()
        lay.addLayout(top_action_row)

        lbl_status = QLabel("Güncellemeleri kontrol etmek için butona tıklayın.")
        lbl_status.setTextFormat(Qt.PlainText)
        lbl_status.setWordWrap(True)
        lbl_status.setStyleSheet("color: #ECEFF1; font-size: 12px;")
        lay.addWidget(lbl_status)

        notes_box = QPlainTextEdit()
        notes_box.setReadOnly(True)
        notes_box.setMinimumHeight(110)
        notes_box.setPlaceholderText("Sürüm notları burada görünecek...")
        lay.addWidget(notes_box)

        progress_bar = QProgressBar()
        progress_bar.setRange(0, 100)
        progress_bar.setValue(0)
        progress_bar.hide()
        lay.addWidget(progress_bar)

        btn_row = QHBoxLayout()
        btn_apply = QPushButton("İndir ve Güncelle")
        btn_apply.setProperty("active", "true")
        btn_apply.setEnabled(False)
        btn_close = QPushButton("Kapat")
        btn_row.addWidget(btn_apply, 1)
        btn_row.addWidget(btn_close)
        lay.addLayout(btn_row)

        signals = _UpdateDialogSignals(dlg)
        state: dict[str, str | None] = {
            "download_url": None,
            "sha256": None,
            "latest": None,
        }

        if self._pending_update_info:
            info0 = self._pending_update_info
            notes_box.setPlainText(
                info0.get("release_notes") or "Sürüm notu belirtilmemiş."
            )
            state["download_url"] = info0.get("download_url")
            state["sha256"] = info0.get("sha256")
            state["latest"] = str(info0.get("latest_version") or "")
            if self._staged_update is not None and self._staged_update[0] == state["latest"]:
                lbl_status.setText(
                    f"✓ v{state['latest']} indirildi ve SHA-256 doğrulandı. Kuruluma hazır!"
                )
                btn_apply.setText("Yeniden Başlat & Güncelle")
                btn_apply.setEnabled(True)
            elif state["download_url"] and state["sha256"]:
                lbl_status.setText(
                    f"✓ Yeni sürüm bulundu: v{state['latest']} (SHA-256 doğrulamalı, indirmeye hazır)"
                )
                btn_apply.setEnabled(True)

        def on_check_done(info: dict) -> None:
            btn_check.setEnabled(True)
            latest = str(info.get("latest_version") or "")
            notes = info.get("release_notes") or "Sürüm notu belirtilmemiş."
            notes_box.setPlainText(notes)
            dl_url = info.get("download_url")
            sha256 = info.get("sha256")
            state["download_url"] = dl_url
            state["sha256"] = sha256
            state["latest"] = latest
            if info.get("has_update"):
                lbl_active_repo.setText(
                    f"GitHub Kaynağı: {get_effective_update_repo(self.store)}"
                )
                record_update_check(self.store)
                if dl_url and sha256:
                    self._pending_update_info = info
                    if self._staged_update is not None and self._staged_update[0] == latest:
                        lbl_status.setText(
                            f"✓ v{latest} indirildi ve SHA-256 doğrulandı. Kuruluma hazır!"
                        )
                        btn_apply.setText("Yeniden Başlat & Güncelle")
                    else:
                        lbl_status.setText(
                            f"✓ Yeni sürüm bulundu: v{latest} (SHA-256 doğrulamalı, indirmeye hazır)"
                        )
                        btn_apply.setText("İndir ve Güncelle")
                    btn_apply.setEnabled(True)
                elif dl_url and not sha256:
                    lbl_status.setText(
                        f"v{latest} bulundu ancak doğrulanmış SHA-256 özeti eksik. Güvenlik nedeniyle güncelleme engellendi."
                    )
                    btn_apply.setEnabled(False)
                else:
                    lbl_status.setText(
                        f"v{latest} yayınlanmış ancak YTM_Terminal.exe dosyası (asset) bulunamadı."
                    )
                    btn_apply.setEnabled(False)
            else:
                lbl_status.setText(f"✓ Güncel sürümü kullanıyorsunuz (v{latest}).")
                btn_apply.setEnabled(False)

        def on_check_error(err: str) -> None:
            btn_check.setEnabled(True)
            btn_apply.setEnabled(False)
            lbl_status.setText(f"Hata: {err}")

        def on_download_progress(pct: int) -> None:
            progress_bar.setValue(pct)

        def on_download_done() -> None:
            self._update_applying = True
            lbl_status.setText("✓ Güncelleme indirildi. Uygulama yeniden başlatılıyor...")
            dlg.accept()
            self.close()

        def on_download_error(err: str) -> None:
            btn_check.setEnabled(True)
            btn_apply.setEnabled(bool(state["download_url"] and state["sha256"]))
            progress_bar.hide()
            lbl_status.setText(f"İndirme hatası: {err}")

        signals.check_done.connect(on_check_done)
        signals.check_error.connect(on_check_error)
        signals.download_progress.connect(on_download_progress)
        signals.download_done.connect(on_download_done)
        signals.download_error.connect(on_download_error)

        def do_check() -> None:
            raw_repo = repo_input.text().strip() or DEFAULT_GITHUB_REPO
            btn_check.setEnabled(False)
            btn_apply.setEnabled(False)
            lbl_status.setText("GitHub kontrol ediliyor...")

            def worker() -> None:
                try:
                    info = check_latest_github_release(raw_repo)
                    if raw_repo == DEFAULT_GITHUB_REPO:
                        self.store.delete_pref(PREF_GITHUB_UPDATE_REPO)
                    else:
                        self.store.set_pref(PREF_GITHUB_UPDATE_REPO, raw_repo)
                    signals.check_done.emit(info)
                except Exception as exc:
                    signals.check_error.emit(str(exc))

            threading.Thread(target=worker, daemon=True).start()

        def do_apply() -> None:
            if (
                self._staged_update is not None
                and self._staged_update[0] == state.get("latest")
            ):
                try:
                    _, stage_dir, tmp_exe, norm_sha = self._staged_update
                    apply_staged_windows_update(
                        stage_dir, tmp_exe, expected_sha256=norm_sha
                    )
                    self._update_applying = True
                    dlg.accept()
                    self.close()
                except Exception as exc:
                    lbl_status.setText(f"Uygulama hatası: {exc}")
                return
            dl_url = state.get("download_url")
            expected_sha = state.get("sha256")
            if not dl_url or not expected_sha:
                return
            btn_check.setEnabled(False)
            btn_apply.setEnabled(False)
            progress_bar.setValue(0)
            progress_bar.show()
            lbl_status.setText("Güncelleme indiriliyor...")

            def worker() -> None:
                try:
                    download_and_apply_windows_update(
                        dl_url,
                        progress_cb=lambda p: signals.download_progress.emit(int(p * 100)),
                        expected_sha256=expected_sha,
                    )
                    signals.download_done.emit()
                except Exception as exc:
                    signals.download_error.emit(str(exc))

            threading.Thread(target=worker, daemon=True).start()

        btn_check.clicked.connect(do_check)
        btn_apply.clicked.connect(do_apply)
        btn_close.clicked.connect(dlg.reject)
        dlg.exec_()

    def closeEvent(self, event) -> None:
        self._cancel_sleep_timer(update_ui=False)
        self._timer.stop()
        self._cleanup_staged_update()
        self.sync_server.stop()
        self.player.stop()
        super().closeEvent(event)


def main() -> None:
    app = QApplication(sys.argv)
    app.setStyleSheet(AMOLED_QSS)
    win = YtmDesktopApp()
    win.show()
    sys.exit(app.exec_())


if __name__ == "__main__":
    main()
