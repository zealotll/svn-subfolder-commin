# SVN 按模块合并与提交工具

一套 Windows 上的 SVN 工作副本工具，用于按子目录合并指定 revision，并通过 TortoiseSVN 提交多个模块。

## 图形界面

从仓库目录双击 [trunk-sync-branch.vbs](trunk-sync-branch/trunk-sync-branch.vbs)。在窗口中选择主干和分支的本地工作副本，然后通过「模块清单」配置相对目录。可在两个方向预演或合并，也可以提交主干后同步分支。

需要 Windows PowerShell 5.1 和 PATH 中的 svn.exe。提交窗口、文件右键操作和提交说明历史使用 TortoiseSVN。

[使用说明](trunk-sync-branch/README.md)
