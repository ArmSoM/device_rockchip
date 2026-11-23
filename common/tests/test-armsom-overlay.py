#!/usr/bin/env python3
"""Regression tests for boot configuration editing; no real /boot is touched."""
import importlib.machinery
import importlib.util
from pathlib import Path
import tempfile
import subprocess
import unittest
from unittest.mock import patch, Mock
import sys
import os
import signal

source = Path(__file__).resolve().parents[1] / 'tools/armsom-overlay'
loader = importlib.machinery.SourceFileLoader('armsom_overlay', str(source))
spec = importlib.util.spec_from_loader(loader.name, loader)
m = importlib.util.module_from_spec(spec)
sys.modules[loader.name] = m
loader.exec_module(m)

TEXT = '''cmdline="console=tty1 rootwait"
enable_uboot_overlays=1
#overlay_start
#dtoverlay=/dtb/overlay/uart.dtbo,speed=1
#dtoverlay=/dtb/overlay/i2c.dtbo
dtoverlay=/dtb/overlay/camera.dtbo
# Keep custom parameters and comments.
dtparam=foo=1
#overlay_end
other=untouched
'''

class OverlayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.boot = Path(self.tmp.name)
        (self.boot/'uEnv').mkdir()
        (self.boot/'dtb/overlay').mkdir(parents=True)
        self.target = self.boot/'uEnv/board.txt'
        self.target.write_text(TEXT)
        self.target.chmod(0o640)
        self.link = self.boot/'uEnv/uEnv.txt'
        self.link.symlink_to('board.txt')
        self.compile(self.boot/'rk-kernel.dtb', '/dts-v1/; / { compatible = "test,board"; };')
        self.overlay('uart', 'uart2', '"uart2", "GPIO4_B4"')
        self.overlay('i2c', 'i2c3', '"i2c3", "GPIO4_B4"')
        self.overlay('camera', 'camera', '"cam0"')
        self.config = m.Config(self.boot)

    def compile(self, path, source):
        subprocess.run(['dtc','-@','-I','dts','-O','dtb','-o',str(path)],
                       input=source, text=True, capture_output=True, check=True)

    def overlay(self, name, title, exclusive, compatible='"test,board", "test,other"'):
        self.compile(self.boot/f'dtb/overlay/{name}.dtbo',
                     '/dts-v1/; /plugin/; / { metadata { title = "'+title+'"; '
                     'compatible = '+compatible+'; exclusive = '+exclusive+'; }; };')

    def test_metadata_does_not_add_entries(self):
        self.overlay('unlisted', 'not in uEnv', '"extra"')
        self.assertEqual({e.name for e in m.Config(self.boot).entries},
                         {'uart.dtbo','i2c.dtbo','camera.dtbo'})

    def test_other_board_uenv(self):
        other=self.boot/'uEnv/other-board.txt'
        other.write_text(TEXT)
        self.link.unlink();self.link.symlink_to('other-board.txt')
        config=m.Config(self.boot)
        self.assertEqual(len(config.entries),3)
        config.save({'i2c.dtbo'})
        self.assertIn('\ndtoverlay=/dtb/overlay/i2c.dtbo',other.read_text())
        self.assertEqual(self.target.read_text(),TEXT)

    def test_list_tracks_manual_edits(self):
        self.assertEqual(self.config.selected(), {'camera.dtbo'})
        self.target.write_text(TEXT.replace('#dtoverlay=/dtb/overlay/uart', 'dtoverlay=/dtb/overlay/uart'))
        self.assertEqual(m.Config(self.boot).selected(), {'camera.dtbo','uart.dtbo'})

    def test_save_preserves_symlink_parameters_without_backup(self):
        self.assertTrue(self.config.save({'uart.dtbo','camera.dtbo'}))
        self.assertTrue(self.link.is_symlink())
        self.assertFalse(list(self.target.parent.glob('*.bak-*')))
        self.assertEqual(self.target.read_text(), TEXT.replace('#dtoverlay=/dtb/overlay/uart', 'dtoverlay=/dtb/overlay/uart'))
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o640)

    def test_noop_creates_no_backup(self):
        self.assertFalse(self.config.save(self.config.selected()))
        self.assertFalse(list(self.target.parent.glob('*.bak-*')))

    def test_remove_preserves_other_settings(self):
        self.config.save(set())
        self.assertEqual(self.target.read_text(), TEXT.replace('\ndtoverlay=/dtb/overlay/camera','\n#dtoverlay=/dtb/overlay/camera'))

    def test_pin_conflict(self):
        with self.assertRaisesRegex(m.ConfigError,'conflicts'):
            self.config.save({'uart.dtbo','i2c.dtbo'})
        self.assertEqual(self.target.read_text(),TEXT)

    def test_missing_selected_dtbo(self):
        (self.boot/'dtb/overlay/uart.dtbo').unlink()
        with self.assertRaisesRegex(m.ConfigError,'Missing'):
            self.config.save({'uart.dtbo'})
        self.config.validate({'camera.dtbo'})

    def test_bad_dtbo(self):
        (self.boot/'dtb/overlay/uart.dtbo').write_bytes(b'not a dtbo')
        with self.assertRaisesRegex(m.ConfigError,'Cannot read DTBO'):
            self.config.validate({'uart.dtbo'})

    def test_global_switch_off(self):
        self.target.write_text(TEXT.replace('enable_uboot_overlays=1','enable_uboot_overlays=0'))
        with self.assertRaisesRegex(m.ConfigError,'enable_uboot_overlays'):
            m.Config(self.boot).validate({'uart.dtbo'})

    def test_concurrent_edit_not_lost(self):
        self.target.write_text(TEXT+'manual=keep\n')
        with self.assertRaisesRegex(m.ConfigError,'changed'):
            self.config.save({'uart.dtbo'})
        self.assertTrue(self.target.read_text().endswith('manual=keep\n'))

    def test_symlink_change_rejected(self):
        other=self.target.with_name('other.txt');other.write_text(TEXT)
        self.link.unlink();self.link.symlink_to('other.txt')
        with self.assertRaisesRegex(m.ConfigError,'changed'):
            self.config.save({'uart.dtbo'})

    def test_failed_replace_preserves_original_without_backup(self):
        with patch.object(m.os,'replace',side_effect=OSError('read only')):
            with self.assertRaises(OSError):self.config.save({'uart.dtbo'})
        self.assertEqual(self.target.read_text(),TEXT)
        self.assertFalse(list(self.target.parent.glob('*.bak-*')))
        self.assertFalse(list(self.target.parent.glob('.board.txt-*')))

    def test_path_escape_rejected(self):
        self.target.write_text(TEXT.replace('/dtb/overlay/uart.dtbo','/../outside.dtbo'))
        with self.assertRaisesRegex(m.ConfigError,'escapes'):m.Config(self.boot)

    def test_config_outside_boot_rejected(self):
        self.link.unlink();self.link.symlink_to('/etc/passwd')
        with self.assertRaisesRegex(m.ConfigError,'inside'):m.Config(self.boot)

    def test_duplicate_markers_or_entries_rejected(self):
        for addition in ['#overlay_start\n','#dtoverlay=/dtb/overlay/uart.dtbo\n']:
            self.target.write_text(TEXT.replace('#overlay_end',addition+'#overlay_end'))
            with self.assertRaises(m.ConfigError):m.Config(self.boot)

    def test_unsupported_syntax_rejected(self):
        self.target.write_text(TEXT.replace('#dtoverlay=', '# dtoverlay='))
        with self.assertRaises(m.ConfigError):m.Config(self.boot)

    def test_embedded_metadata_names_and_resources(self):
        self.assertEqual(self.config.entries[0].label, 'uart2')
        self.assertIn('GPIO4_B4', self.config.entries[0].resources)
        self.assertEqual(self.config.entries[0].compatible, {'test,board','test,other'})

    def test_legacy_overlay_without_metadata(self):
        self.compile(self.boot/'dtb/overlay/uart.dtbo', '/dts-v1/; /plugin/; / {};')
        config=m.Config(self.boot)
        self.assertEqual(config.entries[0].label, 'uart')
        config.save({'uart.dtbo'})

    def test_unmatched_board_rejected(self):
        self.overlay('uart', 'uart2', '"uart2"', '"test,different"')
        with self.assertRaisesRegex(m.ConfigError,'compatible'):
            m.Config(self.boot).save({'uart.dtbo'})
        self.assertEqual(self.target.read_text(),TEXT)

    def test_one_overlay_supports_multiple_boards(self):
        self.compile(self.boot/'rk-kernel.dtb', '/dts-v1/; / { compatible = "test,other"; };')
        m.Config(self.boot).save({'uart.dtbo'})

    def test_metadata_change_requires_reopen(self):
        self.overlay('uart', 'changed', '"new-pin"')
        with self.assertRaisesRegex(m.ConfigError,'metadata changed'):
            self.config.save({'uart.dtbo'})

    def test_no_fdtget_has_actionable_error(self):
        with patch.object(m.shutil,'which',return_value=None):
            with self.assertRaisesRegex(m.ConfigError,'device-tree-compiler'):
                m.Config(self.boot)

    def test_invalid_blob_does_not_bypass_metadata(self):
        (self.boot/'dtb/overlay/uart.dtbo').write_bytes(b'invalid')
        with self.assertRaisesRegex(m.ConfigError,'Cannot read DTBO'):
            m.Config(self.boot)

    def test_unknown_board_rejected_for_restricted_overlay(self):
        (self.boot/'rk-kernel.dtb').unlink()
        with self.assertRaisesRegex(m.ConfigError,'compatible'):
            m.Config(self.boot).save({'uart.dtbo'})

    def test_repeated_save_refreshes_baseline(self):
        self.config.save({'uart.dtbo'})
        self.config.save({'camera.dtbo'})
        self.assertEqual(self.target.read_text(), TEXT)
        self.assertEqual(self.config.selected(), {'camera.dtbo'})
        self.assertFalse(list(self.target.parent.glob('*.bak-*')))

    def test_manual_edit_after_save_is_preserved(self):
        self.config.save({'uart.dtbo'})
        self.target.write_text(self.target.read_text()+'manual=keep\n')
        with self.assertRaisesRegex(m.ConfigError, 'changed'):
            self.config.save({'camera.dtbo'})

    def ui(self, selected):
        ui = object.__new__(m.OverlayUI)
        ui.config = self.config
        ui.initial = self.config.selected()
        ui.selected = selected
        ui.saved = False
        ui.popup = Mock(return_value='Back')
        return ui

    def test_group_comments_are_display_only(self):
        grouped = TEXT.replace('#overlay_start', '# menu-group: Ignored outside block\n#overlay_start')
        grouped = grouped.replace('#dtoverlay=/dtb/overlay/uart', '# menu-group: 40PIN peripherals\n#dtoverlay=/dtb/overlay/uart')
        grouped = grouped.replace('dtoverlay=/dtb/overlay/camera', '# menu-group: Cameras\ndtoverlay=/dtb/overlay/camera')
        self.target.write_text(grouped)
        config = m.Config(self.boot)
        self.assertEqual([e.group for e in config.entries], ['40PIN peripherals', '40PIN peripherals', 'Cameras'])
        self.assertEqual(config.render(config.selected()), grouped.encode())
        config.save({'i2c.dtbo', 'camera.dtbo'})
        self.assertEqual(self.target.read_text(), grouped.replace('#dtoverlay=/dtb/overlay/i2c', 'dtoverlay=/dtb/overlay/i2c'))

    def test_grouped_rows_preserve_selectable_indices(self):
        self.config.entries[0].group = self.config.entries[1].group = '40PIN'
        self.config.entries[2].group = 'Module connector (CN1)'
        rows = m.grouped_rows(self.config.entries, ['UART', 'I2C', 'Camera'])
        self.assertEqual(rows, [(None, '-- 40PIN --'), (0, 'UART'), (1, 'I2C'),
                                (None, '-- Module connector (CN1) --'), (2, 'Camera')])

    def test_legacy_uenv_has_no_added_headings(self):
        self.assertEqual(m.grouped_rows(self.config.entries, ['A', 'B', 'C']),
                         [(0, 'A'), (1, 'B'), (2, 'C')])

    def test_group_navigation_skips_headings(self):
        self.config.entries[0].group = '40PIN'
        self.config.entries[1].group = self.config.entries[2].group = 'Module connector (CN1)'
        ui = self.ui(set())
        ui.row = ui.top = 0
        ui.focus, ui.button = 'list', 2
        ui.status = ''
        ui.normal, ui.heading, ui.active = 0, 1, 2
        ui.base = Mock(return_value=True)
        ui.screen = Mock()
        ui.screen.getmaxyx.return_value = (20, 80)
        ui.screen.getch.side_effect = [m.curses.KEY_DOWN, ord(' '), 27]
        ui.put, ui.button_row = Mock(), Mock()
        ui.review = Mock(return_value=True)
        ui.run()
        self.assertEqual(ui.row, 1)
        self.assertEqual(ui.selected, {'i2c.dtbo'})
        self.assertTrue(any('-- 40PIN --' in str(c) for c in ui.put.call_args_list))
        self.assertTrue(any('Group: Module connector (CN1)' in str(c) for c in ui.put.call_args_list))

    def test_review_back_does_not_write(self):
        ui = self.ui({'uart.dtbo'})
        self.assertFalse(ui.review())
        self.assertEqual(self.target.read_text(), TEXT)
        self.assertEqual(ui.popup.call_args.args[-2:], (('OK', 'Back'), 1))

    def test_review_ok_saves(self):
        ui = self.ui({'uart.dtbo'})
        ui.popup.return_value = 'OK'
        self.assertTrue(ui.review())
        self.assertEqual(self.config.selected(), {'uart.dtbo'})
        self.assertFalse(list(self.target.parent.glob('*.bak-*')))

    def test_ui_conflict_prevents_exit(self):
        ui = self.ui({'uart.dtbo', 'i2c.dtbo'})
        ui.popup.return_value = 'OK'
        self.assertFalse(ui.review())
        self.assertEqual(self.target.read_text(), TEXT)
        self.assertEqual(ui.popup.call_args.args[0], 'Cannot save')

class ConsoleTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.level=Path(self.tmp.name)/'printk';self.level.write_text('7 4 1 7\n')
    def test_restore_on_exit(self):
        with patch.dict(os.environ,{'TERM':'vt220'}):
            with m.console_session(True,self.level):
                self.assertEqual(self.level.read_text(),'1\n')
                self.assertEqual(os.environ['TERM'],'xterm')
            self.assertEqual(os.environ['TERM'],'vt220')
        self.assertEqual(self.level.read_text(),'7\n')
    def test_restore_on_exception(self):
        with self.assertRaises(RuntimeError):
            with m.console_session(True,self.level):raise RuntimeError('test')
        self.assertEqual(self.level.read_text(),'7\n')
    def test_restore_on_termination_signal(self):
        before=signal.getsignal(signal.SIGTERM)
        with self.assertRaises(SystemExit):
            with m.console_session(True,self.level):signal.raise_signal(signal.SIGTERM)
        self.assertEqual(self.level.read_text(),'7\n')
        self.assertEqual(signal.getsignal(signal.SIGTERM),before)
    def test_ssh_does_not_change_global_level(self):
        with patch.dict(os.environ,{'TERM':'vt220'}):
            with m.console_session(False,self.level):
                self.assertEqual(os.environ['TERM'],'vt220')
                self.assertEqual(self.level.read_text(),'7 4 1 7\n')
        self.assertEqual(self.level.read_text(),'7 4 1 7\n')
    def test_external_change_preserved(self):
        with m.console_session(True,self.level):self.level.write_text('4\n')
        self.assertEqual(self.level.read_text(),'4\n')
    def test_already_quiet_preserved(self):
        self.level.write_text('0 4 1 7\n')
        with m.console_session(True,self.level):pass
        self.assertEqual(self.level.read_text(),'0 4 1 7\n')


class QueryTests(unittest.TestCase):
    def query(self, reads, ready):
        return (patch.object(m.os,'read',side_effect=reads),
                patch.object(m.select,'select',side_effect=ready))
    def test_window_response_and_keyboard_preservation(self):
        with patch.object(m.os,'write'), patch.object(m.fcntl,'ioctl') as ioctl, patch.object(m.curses,'ungetch') as push, patch.object(m.os,'read',side_effect=[b'x\x1b[8;42;',b'159t']), patch.object(m.select,'select',return_value=([0],[],[])):
            self.assertEqual(m.query_console_size(),(42,159))
            push.assert_called_once_with(ord('x'))
            ioctl.assert_called_once()
    def test_cursor_response_fallback(self):
        with patch.object(m.os,'write') as write, patch.object(m.fcntl,'ioctl'), patch.object(m.curses,'ungetch'), patch.object(m.os,'read',return_value=b'\x1b[50;180R'), patch.object(m.select,'select',side_effect=[([],[],[]),([0],[],[])]):
            self.assertEqual(m.query_console_size(),(50,180))
            self.assertEqual(write.call_count,2)
    def test_unresponsive_terminal_keeps_existing_size(self):
        with patch.object(m.os,'write'), patch.object(m.fcntl,'ioctl') as ioctl, patch.object(m.select,'select',return_value=([],[],[])):
            self.assertIsNone(m.query_console_size())
            ioctl.assert_not_called()


if __name__ == '__main__':
    unittest.main()
