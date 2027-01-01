**Double Finder**

Double Finder is a dual-pane file manager for macOS, modeled on Total Commander.

**Panels**
Two independent panels sit side by side. The **active** panel has the focus; press **Tab** to switch sides. File operations (copy, move) go from the active panel to the other one. Press **⌘U** to swap the two panels.

**Navigating**
Double-click a folder or press **Return** to enter it; **Backspace** goes to the parent. Use the path bar or **⌘⇧G** (Go to Folder) to jump anywhere. **⌘L** focuses the command line; **⌘⇧T** opens a terminal in the current folder.

**Tabs**
Each panel has folder tabs: **⌘T** opens a new tab, **⌘W** closes it, click a tab to switch.

**Selecting & Filtering**
**⌘A** selects all. Type **+ / - / \*** to select, unselect, or invert by wildcard pattern. **⌘F** opens a quick filter to narrow the list as you type.

**File Operations (function keys)**
**F3** Quick Look · **F4** edit · **F5** copy · **F6** move · **F7** new folder · **F8** delete. **⌘⌫** moves files to Trash. Rename a file by clicking its name or via the right-click menu.

Copy and move merge matching folders and keep items unique to the destination. By default, files without conflicts transfer first. Review the paths, sizes and modification times side by side, or choose **Compare by Content**. **Overwrite** and **Skip** affect one file. **Overwrite All** and **Skip All** also apply to the remaining conflicts in this job. Cancel stops future transfers and keeps completed work. Skipped files stay at the source when moving.

Under **More options**, **Keep Both** adds a number to the incoming file. For the remaining conflicts, you can automatically rename incoming files or overwrite only when the source is newer, larger or smaller. Choose a rule in the F5/F6 dialog and check **Use as default** to reuse it on future F5/F6 transfers.

**Archives**
Press Return to browse ZIP, TAR, 7z, RAR and other archives like folders. Press **⌥F6** to extract an archive. You can cancel during extraction. Encrypted archives prompt for a password.

Press **⌥F5** to pack the selection into the other panel. Packing skips system metadata such as `.DS_Store`, `._*`, `__MACOSX` and `Thumbs.db` and temporary Office files such as `~$budget.xlsx` at every level. It keeps configuration files such as `.env` and `.gitignore`.

**Connect to Server**
**⌘K** opens one connection window for **SFTP**, **S3-compatible object storage** (AWS S3, MinIO, R2, Huawei OBS, …), and **SMB/NAS** — with live Bonjour discovery of servers on your network and a saved address book. Remote folders (and archives on SFTP) browse like local ones; S3 buckets/objects browse as folders/files. Copying to/from a server shows a progress bar (count-based for S3) and uses the same folder merge and file conflict choices.

**Editing remote files**
Press **F4** on an S3 or SFTP file to edit a local copy. After you save and switch back to Double Finder, it offers to upload your changes back to the server.

**Find & Sync**
**⌘⇧F** finds files by name or content. The Commands menu offers directory comparison and synchronization. Select a file in each panel and choose **Commands → Compare by Content** to see text changes side by side or check whether two binary files match. Each text pane highlights its file type. Choose **Context lines** to show three lines around each change, or click the overview on the left to jump to a location.

**View**
Click a panel and press **⌘1 / ⌘2 / ⌘3** to switch it to Full, Brief, or Thumbnails. Each panel remembers its own view. **⌘⇧D** toggles the directory tree; **⌘⇧B** flattens a subtree (branch view).

**Settings & Language**
Open Settings with **⌘,**. The General tab has a **Language** menu — Double Finder ships Chinese, Japanese, English, Korean, German, and French, switchable live.
