function New-TrayIcon {
    param(
        [ValidateSet('idle', 'running', 'ok', 'error', 'paused')]
        [string]$State = 'idle',
        [System.Drawing.Color]$Color = [System.Drawing.Color]::FromArgb(37, 99, 235)
    )

    if ($script:TrayAssetDir -and $State) {
        $iconPath = Join-Path $script:TrayAssetDir ('tray-{0}.ico' -f $State)
        if (Test-Path -LiteralPath $iconPath -PathType Leaf) {
            $loadedIcon = $null
            try {
                try {
                    $loadedIcon = [System.Drawing.Icon]::new($iconPath, [System.Windows.Forms.SystemInformation]::SmallIconSize)
                }
                catch {
                    $loadedIcon = [System.Drawing.Icon]::new($iconPath)
                }
                if ($loadedIcon) {
                    return [pscustomobject]@{
                        Icon   = $loadedIcon
                        Bitmap = $null
                    }
                }
            }
            catch {
                if ($loadedIcon) {
                    try { $loadedIcon.Dispose() } catch { }
                    $loadedIcon = $null
                }
            }
        }
    }

    $size = 32
    $bitmap = [System.Drawing.Bitmap]::new($size, $size)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $graphics.Clear([System.Drawing.Color]::Transparent)

            $circleBrush = [System.Drawing.SolidBrush]::new($Color)
            try {
                $graphics.FillEllipse($circleBrush, 2, 2, $size - 4, $size - 4)
            }
            finally {
                $circleBrush.Dispose()
            }

            $glyphBrush = [System.Drawing.SolidBrush]::new([System.Drawing.Color]::White)
            $glyphPen = $null
            try {
                switch ($State) {
                    'ok' {
                        $glyphPen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]3.5)
                        $glyphPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
                        $checkPoints = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(9, 16),
                            [System.Drawing.PointF]::new(14, 21),
                            [System.Drawing.PointF]::new(23, 11)
                        )
                        $graphics.DrawLines($glyphPen, $checkPoints)
                    }
                    'error' {
                        $glyphPen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]3.4)
                        $glyphPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $graphics.DrawLine($glyphPen, 16, 9, 16, 18)
                        $graphics.FillEllipse($glyphBrush, 14, 21, 4, 4)
                    }
                    'paused' {
                        $graphics.FillRectangle($glyphBrush, 10, 10, 4, 12)
                        $graphics.FillRectangle($glyphBrush, 18, 10, 4, 12)
                    }
                    'running' {
                        # Circular sync arrows, distinct from the idle upload arrow.
                        $glyphPen = [System.Drawing.Pen]::new([System.Drawing.Color]::White, [single]3.2)
                        $glyphPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $glyphPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
                        $arcRect = [System.Drawing.RectangleF]::new(8, 8, 16, 16)
                        $graphics.DrawArc($glyphPen, $arcRect, 200, 110)
                        $graphics.DrawArc($glyphPen, $arcRect, 20, 110)
                        $topArrow = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(18, 6),
                            [System.Drawing.PointF]::new(25, 11),
                            [System.Drawing.PointF]::new(19, 14)
                        )
                        $graphics.FillPolygon($glyphBrush, $topArrow)
                        $bottomArrow = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(14, 26),
                            [System.Drawing.PointF]::new(7, 21),
                            [System.Drawing.PointF]::new(13, 18)
                        )
                        $graphics.FillPolygon($glyphBrush, $bottomArrow)
                    }
                    default {
                        $arrowPoints = [System.Drawing.PointF[]]@(
                            [System.Drawing.PointF]::new(16, 7),
                            [System.Drawing.PointF]::new(24, 16),
                            [System.Drawing.PointF]::new(19, 16),
                            [System.Drawing.PointF]::new(19, 25),
                            [System.Drawing.PointF]::new(13, 25),
                            [System.Drawing.PointF]::new(13, 16),
                            [System.Drawing.PointF]::new(8, 16)
                        )
                        $graphics.FillPolygon($glyphBrush, $arrowPoints)
                    }
                }
            }
            finally {
                if ($glyphPen) {
                    $glyphPen.Dispose()
                }
                $glyphBrush.Dispose()
            }
        }
        finally {
            $graphics.Dispose()
        }

        $hIcon = $bitmap.GetHicon()
        $iconFromHandle = [System.Drawing.Icon]::FromHandle($hIcon)
        # Icon.FromHandle does not own the HICON, so clone it into an owned icon
        # and release the native handle. If DestroyIcon is unavailable the small
        # handle leak is bounded to the few cached tray icons.
        $ownedIcon = [System.Drawing.Icon]::new($iconFromHandle, $iconFromHandle.Size)
        $iconFromHandle.Dispose()
        try {
            if (-not ('TallyBackup.NativeIconMethods' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace TallyBackup {
    public static class NativeIconMethods {
        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool DestroyIcon(IntPtr hIcon);
    }
}
'@
            }
            [void][TallyBackup.NativeIconMethods]::DestroyIcon($hIcon)
        }
        catch { }
        return [pscustomobject]@{
            Icon   = $ownedIcon
            Bitmap = $bitmap
        }
    }
    catch {
        try { $bitmap.Dispose() } catch { }
        throw
    }
}

function New-NumberBox {
    param(
        [int]$Value,
        [int]$Minimum,
        [int]$Maximum
    )

    $box = New-Object System.Windows.Forms.NumericUpDown
    $box.Minimum = [decimal]$Minimum
    $box.Maximum = [decimal]$Maximum
    $box.Value = [decimal]$Value
    $box.Width = 110
    return $box
}

function Initialize-BrandFontCollection {
    if ($script:BrandFontFamily -and $script:BrandFontCollection) {
        return
    }
    $collection = $null
    try {
        $regularPath = [string]$script:BrandFontRegularPath
        $boldPath = [string]$script:BrandFontBoldPath
        if (-not $regularPath -or -not $boldPath) {
            return
        }
        if (-not (Test-Path -LiteralPath $regularPath -PathType Leaf)) {
            return
        }
        if (-not (Test-Path -LiteralPath $boldPath -PathType Leaf)) {
            return
        }
        $collection = New-Object System.Drawing.Text.PrivateFontCollection
        $collection.AddFontFile($regularPath)
        $collection.AddFontFile($boldPath)
        $family = $null
        $families = @($collection.Families)
        foreach ($candidate in $families) {
            if ($candidate -and $candidate.Name -eq 'Nexa Text Pro') {
                $family = $candidate
                break
            }
        }
        if (-not $family) {
            foreach ($candidate in $families) {
                if ($candidate) {
                    $family = $candidate
                    break
                }
            }
        }
        if (-not $family) {
            return
        }
        # Keep both the collection and family alive for the app lifetime so the
        # private fonts remain usable; they are not disposed here.
        $script:BrandFontCollection = $collection
        $script:BrandFontFamily = $family
        $collection = $null
    }
    catch {
        $script:BrandFontCollection = $null
        $script:BrandFontFamily = $null
    }
    finally {
        if ($collection) {
            try { $collection.Dispose() } catch { }
        }
    }
}

function New-BrandFont {
    param(
        [Parameter(Mandatory = $true)][single]$Size,
        [System.Drawing.FontStyle]$Style = [System.Drawing.FontStyle]::Regular
    )

    $effectiveStyle = [System.Drawing.FontStyle]::Regular
    if ((([int]$Style -band [int][System.Drawing.FontStyle]::Bold) -ne 0)) {
        $effectiveStyle = [System.Drawing.FontStyle]::Bold
    }

    Initialize-BrandFontCollection
    if ($script:BrandFontFamily) {
        try {
            if ($script:BrandFontFamily.IsStyleAvailable($effectiveStyle)) {
                return [System.Drawing.Font]::new($script:BrandFontFamily, $Size, $effectiveStyle)
            }
        }
        catch { }
        if ($effectiveStyle -ne [System.Drawing.FontStyle]::Bold) {
            try {
                if ($script:BrandFontFamily.IsStyleAvailable([System.Drawing.FontStyle]::Regular)) {
                    return [System.Drawing.Font]::new($script:BrandFontFamily, $Size, [System.Drawing.FontStyle]::Regular)
                }
                return [System.Drawing.Font]::new($script:BrandFontFamily, $Size)
            }
            catch { }
        }
    }
    try {
        return [System.Drawing.Font]::new('Segoe UI', $Size, $effectiveStyle)
    }
    catch {
        return [System.Drawing.Font]::new('Segoe UI', $Size)
    }
}

function New-SettingsTextBox {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [AllowEmptyString()][string]$Text = '',
        [Parameter(Mandatory = $true)][System.Drawing.Font]$Font
    )

    $box = New-Object System.Windows.Forms.TextBox
    $box.Text = $Text
    $box.Font = $Font
    $box.Margin = [System.Windows.Forms.Padding]::new(0)
    if (-not $Palette.HighContrast) {
        $box.BackColor = $Palette.Input
        $box.ForeColor = $Palette.InputText
    }
    return $box
}

function New-SecondaryButton {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Text
    )

    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.AutoSize = $false
    $button.Size = [System.Drawing.Size]::new(88, 30)
    $button.MinimumSize = [System.Drawing.Size]::new(86, 30)
    $button.Margin = [System.Windows.Forms.Padding]::new(0)
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.UseVisualStyleBackColor = $false
    $button.FlatAppearance.BorderSize = 1
    $button.FlatAppearance.BorderColor = $Palette.SecondaryBorder
    $button.BackColor = $Palette.SecondaryBack
    $button.ForeColor = $Palette.SecondaryText
    $button.FlatAppearance.MouseOverBackColor = $Palette.Hover
    $button.FlatAppearance.MouseDownBackColor = $Palette.Pressed
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Palette.HighContrast) {
        $button.FlatStyle = [System.Windows.Forms.FlatStyle]::System
        $button.UseVisualStyleBackColor = $true
        $button.BackColor = [System.Drawing.SystemColors]::Control
        $button.ForeColor = [System.Drawing.SystemColors]::ControlText
    }
    return $button
}

function New-PrimaryButton {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][System.Drawing.Font]$Font,
        [int]$Width = 148
    )

    $button = New-Object System.Windows.Forms.Button
    $button.Text = $Text
    $button.AutoSize = $false
    $button.Size = [System.Drawing.Size]::new($Width, 36)
    $button.MinimumSize = [System.Drawing.Size]::new(132, 36)
    $button.Margin = [System.Windows.Forms.Padding]::new(0)
    $button.Font = $Font
    $button.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $button.UseVisualStyleBackColor = $false
    $button.FlatAppearance.BorderSize = 0
    $button.BackColor = $Palette.Accent
    $button.ForeColor = $Palette.PrimaryText
    $button.FlatAppearance.MouseOverBackColor = $Palette.AccentDark
    $button.FlatAppearance.MouseDownBackColor = $Palette.AccentPressed
    $button.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Palette.HighContrast) {
        $button.FlatStyle = [System.Windows.Forms.FlatStyle]::System
        $button.UseVisualStyleBackColor = $true
        $button.BackColor = [System.Drawing.SystemColors]::Highlight
        $button.ForeColor = [System.Drawing.SystemColors]::HighlightText
    }
    return $button
}

function Add-CardRow {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Forms.TableLayoutPanel]$Card,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Control
    )

    $row = $Card.RowCount
    $Card.RowCount = $row + 1
    [void]$Card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$Card.Controls.Add($Control, 0, $row)
}

function New-SettingsCard {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][System.Drawing.Font]$TitleFont
    )

    $card = New-Object System.Windows.Forms.TableLayoutPanel
    $card.Dock = [System.Windows.Forms.DockStyle]::Fill
    $card.AutoSize = $true
    $card.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $card.ColumnCount = 1
    $card.RowCount = 1
    $card.BackColor = $Palette.Card
    $card.Padding = [System.Windows.Forms.Padding]::new(18, 15, 18, 17)
    $card.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 14)
    $card.TabStop = $false
    [void]$card.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$card.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $card.Add_Paint({
        param($sender, $e)
        $isHc = [System.Windows.Forms.SystemInformation]::HighContrast
        if ($isHc) {
            $borderColor = [System.Drawing.SystemColors]::ControlDark
        }
        else {
            $borderColor = [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0')
        }
        $pen = [System.Drawing.Pen]::new($borderColor)
        try {
            $e.Graphics.DrawRectangle($pen, 0, 0, $sender.Width - 1, $sender.Height - 1)
        }
        finally {
            $pen.Dispose()
        }
    })

    $titleRow = New-Object System.Windows.Forms.TableLayoutPanel
    $titleRow.Dock = [System.Windows.Forms.DockStyle]::Fill
    $titleRow.AutoSize = $true
    $titleRow.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $titleRow.ColumnCount = 2
    $titleRow.RowCount = 1
    $titleRow.BackColor = $Palette.Card
    $titleRow.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 12)
    $titleRow.TabStop = $false
    [void]$titleRow.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
    [void]$titleRow.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$titleRow.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $accentBar = New-Object System.Windows.Forms.Panel
    $accentBar.Size = [System.Drawing.Size]::new(4, 16)
    $accentBar.Margin = [System.Windows.Forms.Padding]::new(0, 3, 10, 0)
    $accentBar.BackColor = $Palette.Accent
    $accentBar.TabStop = $false

    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = $Title
    $titleLabel.AutoSize = $true
    $titleLabel.Font = $TitleFont
    $titleLabel.ForeColor = $Palette.Text
    $titleLabel.BackColor = $Palette.Card
    $titleLabel.Margin = [System.Windows.Forms.Padding]::new(0)
    $titleLabel.UseMnemonic = $false

    [void]$titleRow.Controls.Add($accentBar, 0, 0)
    [void]$titleRow.Controls.Add($titleLabel, 1, 0)
    [void]$card.Controls.Add($titleRow, 0, 0)
    return $card
}

function New-FieldRow {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Palette,
        [Parameter(Mandatory = $true)][string]$LabelText,
        [Parameter(Mandatory = $true)][System.Windows.Forms.Control]$Control,
        [int]$LabelWidth = 215
    )

    $row = New-Object System.Windows.Forms.TableLayoutPanel
    $row.Dock = [System.Windows.Forms.DockStyle]::Fill
    $row.AutoSize = $true
    $row.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $row.ColumnCount = 2
    $row.RowCount = 1
    $row.BackColor = $Palette.Card
    $row.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 10)
    $row.TabStop = $false
    [void]$row.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Absolute, $LabelWidth))
    [void]$row.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
    [void]$row.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $LabelText
    $label.AutoSize = $true
    $label.MaximumSize = [System.Drawing.Size]::new([Math]::Max(80, $LabelWidth - 14), 0)
    $label.ForeColor = $Palette.Text
    $label.BackColor = $Palette.Card
    $label.Margin = [System.Windows.Forms.Padding]::new(0, 6, 12, 0)
    $label.UseMnemonic = $false
    $Control.Margin = [System.Windows.Forms.Padding]::new(0)
    [void]$row.Controls.Add($label, 0, 0)
    [void]$row.Controls.Add($Control, 1, 0)
    return $row
}

function Show-SettingsDialog {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [switch]$FirstRun
    )

    $ui = @{}

    $ownedFonts = New-Object System.Collections.ArrayList
    $ownedImages = New-Object System.Collections.ArrayList
    $ownedIcons = New-Object System.Collections.ArrayList
    $form = $null
    $tips = $null
    $script:SettingsUi = $null

    try {
        $highContrast = [bool][System.Windows.Forms.SystemInformation]::HighContrast
        $palette = @{
            HighContrast   = $highContrast
            Surface        = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#F4F7FB') })
            Card           = $(if ($highContrast) { [System.Drawing.SystemColors]::Window } else { [System.Drawing.ColorTranslator]::FromHtml('#FFFFFF') })
            Text           = $(if ($highContrast) { [System.Drawing.SystemColors]::WindowText } else { [System.Drawing.ColorTranslator]::FromHtml('#0F172A') })
            Muted          = $(if ($highContrast) { [System.Drawing.SystemColors]::GrayText } else { [System.Drawing.ColorTranslator]::FromHtml('#64748B') })
            Accent         = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#2563EB') })
            AccentDark     = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#1D4ED8') })
            AccentPressed  = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDarkDark } else { [System.Drawing.ColorTranslator]::FromHtml('#1E40AF') })
            PrimaryText    = $(if ($highContrast) { [System.Drawing.SystemColors]::HighlightText } else { [System.Drawing.Color]::White })
            Header         = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#1E3A8A') })
            HeaderStripe   = $(if ($highContrast) { [System.Drawing.SystemColors]::Highlight } else { [System.Drawing.ColorTranslator]::FromHtml('#3B82F6') })
            HeaderText     = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.Color]::White })
            HeaderMuted    = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.ColorTranslator]::FromHtml('#DBEAFE') })
            BadgeBack      = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#DBEAFE') })
            BadgeText      = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.ColorTranslator]::FromHtml('#1E3A8A') })
            CalloutBack    = $(if ($highContrast) { [System.Drawing.SystemColors]::Info } else { [System.Drawing.ColorTranslator]::FromHtml('#EFF6FF') })
            CalloutText    = $(if ($highContrast) { [System.Drawing.SystemColors]::InfoText } else { [System.Drawing.ColorTranslator]::FromHtml('#1D4ED8') })
            Footer         = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.Color]::White })
            SecondaryBack  = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.Color]::White })
            SecondaryText  = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlText } else { [System.Drawing.ColorTranslator]::FromHtml('#334155') })
            SecondaryBorder = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDark } else { [System.Drawing.ColorTranslator]::FromHtml('#CBD5E1') })
            Hover          = $(if ($highContrast) { [System.Drawing.SystemColors]::Control } else { [System.Drawing.ColorTranslator]::FromHtml('#F1F5F9') })
            Pressed        = $(if ($highContrast) { [System.Drawing.SystemColors]::ControlDark } else { [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0') })
            Input          = $(if ($highContrast) { [System.Drawing.SystemColors]::Window } else { [System.Drawing.Color]::White })
            InputText      = $(if ($highContrast) { [System.Drawing.SystemColors]::WindowText } else { [System.Drawing.ColorTranslator]::FromHtml('#0F172A') })
        }

        $form = New-Object System.Windows.Forms.Form
        $ui.Form = $form
        if ($FirstRun) {
            $form.Text = 'Tally Backup - Setup'
        }
        else {
            $form.Text = 'Tally Backup Settings'
        }
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.ShowInTaskbar = $true
        $form.AutoScaleDimensions = [System.Drawing.SizeF]::new(96, 96)
        $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
        $form.ClientSize = [System.Drawing.Size]::new(680, 820)
        # FixedDialog prevents user resizing; keep MinimumSize unconstrained so DPI-screen clamping is never blocked.
        $form.MinimumSize = [System.Drawing.Size]::Empty
        $form.BackColor = $palette.Surface
        $form.ForeColor = $palette.Text
        $form.Add_Load({
            param($sender, $e)
            try {
                $area = [System.Windows.Forms.Screen]::FromControl($sender).WorkingArea
                if (-not $area -or $area.Width -le 0 -or $area.Height -le 0) {
                    return
                }
                $marginWidth = 40
                $marginHeight = 48
                $floorWidth = 420
                $floorHeight = 360
                $maxWidth = [Math]::Max($floorWidth, $area.Width - $marginWidth)
                $maxHeight = [Math]::Max($floorHeight, $area.Height - $marginHeight)
                $targetWidth = [Math]::Min($sender.Width, $maxWidth)
                $targetHeight = [Math]::Min($sender.Height, $maxHeight)
                if ($targetWidth -ne $sender.Width -or $targetHeight -ne $sender.Height) {
                    $sender.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
                    $sender.Width = $targetWidth
                    $sender.Height = $targetHeight
                    $x = $area.X + [Math]::Max(0, [int](($area.Width - $sender.Width) / 2))
                    $y = $area.Y + [Math]::Max(0, [int](($area.Height - $sender.Height) / 2))
                    $sender.Location = [System.Drawing.Point]::new($x, $y)
                }
            }
            catch { }
        })

        $formFont = New-BrandFont -Size ([single]9)
        $headerTitleFont = New-BrandFont -Size ([single]17) -Style ([System.Drawing.FontStyle]::Bold)
        $headerSubtitleFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Regular)
        $badgeFont = New-BrandFont -Size ([single]7.5) -Style ([System.Drawing.FontStyle]::Bold)
        $sectionFont = New-BrandFont -Size ([single]11) -Style ([System.Drawing.FontStyle]::Bold)
        $hintFont = New-BrandFont -Size ([single]8.5) -Style ([System.Drawing.FontStyle]::Regular)
        $inputFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Regular)
        $calloutFont = New-BrandFont -Size ([single]9) -Style ([System.Drawing.FontStyle]::Bold)
        $primaryButtonFont = New-BrandFont -Size ([single]9.5) -Style ([System.Drawing.FontStyle]::Bold)
        foreach ($font in @($formFont, $headerTitleFont, $headerSubtitleFont, $badgeFont, $sectionFont, $hintFont, $inputFont, $calloutFont, $primaryButtonFont)) {
            [void]$ownedFonts.Add($font)
        }
        $form.Font = $formFont

        $brandedIconLoaded = $false
        if ($script:AppIconPath -and (Test-Path -LiteralPath $script:AppIconPath -PathType Leaf)) {
            $brandedIcon = $null
            try {
                $brandedIcon = [System.Drawing.Icon]::new($script:AppIconPath)
                [void]$ownedIcons.Add($brandedIcon)
                $form.Icon = $brandedIcon
                $brandedIconLoaded = $true
            }
            catch {
                if ($brandedIcon) {
                    try { $brandedIcon.Dispose() } catch { }
                }
            }
        }
        if (-not $brandedIconLoaded) {
            if ($script:IconCache -and $script:IconCache['idle'] -and $script:IconCache['idle'].Icon) {
                $form.Icon = $script:IconCache['idle'].Icon
            }
            else {
                try {
                    $fallbackEntry = New-TrayIcon -State 'idle' -Color ([System.Drawing.ColorTranslator]::FromHtml('#2563EB'))
                    if ($fallbackEntry) {
                        if ($fallbackEntry.Icon) {
                            [void]$ownedIcons.Add($fallbackEntry.Icon)
                            $form.Icon = $fallbackEntry.Icon
                        }
                        if ($fallbackEntry.Bitmap) {
                            [void]$ownedImages.Add($fallbackEntry.Bitmap)
                        }
                    }
                }
                catch { }
            }
        }

        $headerPanel = New-Object System.Windows.Forms.Panel
        $headerPanel.Dock = [System.Windows.Forms.DockStyle]::Top
        $headerPanel.Height = 96
        $headerPanel.BackColor = $palette.Header
        $headerPanel.TabIndex = 2

        $headerLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $headerLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
        $headerLayout.BackColor = $palette.Header
        $headerLayout.ColumnCount = 3
        $headerLayout.RowCount = 1
        $headerLayout.Padding = [System.Windows.Forms.Padding]::new(24, 13, 24, 12)
        $headerLayout.TabStop = $false
        [void]$headerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Absolute, 68))
        [void]$headerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$headerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$headerLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))

        $brandPicture = New-Object System.Windows.Forms.PictureBox
        $brandPicture.Size = [System.Drawing.Size]::new(52, 52)
        $brandPicture.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::Zoom
        $brandPicture.BackColor = $palette.Header
        $brandPicture.Margin = [System.Windows.Forms.Padding]::new(0, 0, 14, 0)
        $brandPicture.Anchor = [System.Windows.Forms.AnchorStyles]::Left
        $brandPicture.TabStop = $false
        $brandPicture.AccessibleName = 'Tally Backup logo'
        $brandLoaded = $false
        try {
            if ($script:BrandMarkPath -and (Test-Path -LiteralPath $script:BrandMarkPath -PathType Leaf)) {
                $loadedBrand = [System.Drawing.Image]::FromFile($script:BrandMarkPath)
                try {
                    $brandBitmap = [System.Drawing.Bitmap]::new($loadedBrand)
                }
                finally {
                    $loadedBrand.Dispose()
                }
                [void]$ownedImages.Add($brandBitmap)
                $brandPicture.Image = $brandBitmap
                $brandLoaded = $true
            }
        }
        catch {
            $brandLoaded = $false
        }
        if (-not $brandLoaded) {
            $brandPicture.Visible = $false
            $headerLayout.ColumnStyles[0].Width = 0
        }

        $titleStack = New-Object System.Windows.Forms.TableLayoutPanel
        $titleStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $titleStack.BackColor = $palette.Header
        $titleStack.ColumnCount = 1
        $titleStack.RowCount = 2
        $titleStack.Margin = [System.Windows.Forms.Padding]::new(0, 4, 16, 0)
        $titleStack.TabStop = $false
        [void]$titleStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$titleStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$titleStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))

        $lblTitle = New-Object System.Windows.Forms.Label
        $lblTitle.Text = 'Tally Backup'
        $lblTitle.AutoSize = $true
        $lblTitle.Font = $headerTitleFont
        $lblTitle.ForeColor = $palette.HeaderText
        $lblTitle.BackColor = $palette.Header
        $lblTitle.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 2)
        $lblTitle.UseMnemonic = $false

        $lblSubtitle = New-Object System.Windows.Forms.Label
        $lblSubtitle.Text = 'Secure Tally backups to Google Cloud Storage'
        $lblSubtitle.AutoSize = $true
        $lblSubtitle.Font = $headerSubtitleFont
        $lblSubtitle.ForeColor = $palette.HeaderMuted
        $lblSubtitle.BackColor = $palette.Header
        $lblSubtitle.Margin = [System.Windows.Forms.Padding]::new(0)
        $lblSubtitle.UseMnemonic = $false

        [void]$titleStack.Controls.Add($lblTitle, 0, 0)
        [void]$titleStack.Controls.Add($lblSubtitle, 0, 1)

        $badgeText = 'SETTINGS'
        if ($FirstRun) {
            $badgeText = 'FIRST-TIME SETUP'
        }
        $lblBadge = New-Object System.Windows.Forms.Label
        $lblBadge.Text = $badgeText
        $lblBadge.AutoSize = $true
        $lblBadge.Font = $badgeFont
        $lblBadge.ForeColor = $palette.BadgeText
        $lblBadge.BackColor = $palette.BadgeBack
        $lblBadge.Padding = [System.Windows.Forms.Padding]::new(8, 4, 8, 4)
        $lblBadge.Margin = [System.Windows.Forms.Padding]::new(8, 4, 0, 0)
        $lblBadge.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
        $lblBadge.UseMnemonic = $false

        [void]$headerLayout.Controls.Add($brandPicture, 0, 0)
        [void]$headerLayout.Controls.Add($titleStack, 1, 0)
        [void]$headerLayout.Controls.Add($lblBadge, 2, 0)

        $headerStripe = New-Object System.Windows.Forms.Panel
        $headerStripe.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $headerStripe.Height = 3
        $headerStripe.BackColor = $palette.HeaderStripe
        $headerStripe.TabStop = $false

        [void]$headerPanel.Controls.Add($headerLayout)
        [void]$headerPanel.Controls.Add($headerStripe)

        $footerPanel = New-Object System.Windows.Forms.Panel
        $footerPanel.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $footerPanel.Height = 72
        $footerPanel.BackColor = $palette.Footer
        $footerPanel.TabIndex = 1
        $footerPanel.Add_Paint({
            param($sender, $e)
            $isHc = [System.Windows.Forms.SystemInformation]::HighContrast
            if ($isHc) {
                $lineColor = [System.Drawing.SystemColors]::ControlDark
            }
            else {
                $lineColor = [System.Drawing.ColorTranslator]::FromHtml('#E2E8F0')
            }
            $pen = [System.Drawing.Pen]::new($lineColor)
            try {
                $e.Graphics.DrawLine($pen, 0, 0, $sender.Width, 0)
            }
            finally {
                $pen.Dispose()
            }
        })

        $footerLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $footerLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
        $footerLayout.BackColor = $palette.Footer
        $footerLayout.ColumnCount = 3
        $footerLayout.RowCount = 1
        $footerLayout.Padding = [System.Windows.Forms.Padding]::new(24, 12, 24, 12)
        $footerLayout.TabStop = $false
        [void]$footerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$footerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$footerLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$footerLayout.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))

        $lblFooterHint = New-Object System.Windows.Forms.Label
        $lblFooterHint.Text = 'Settings are saved on this PC.'
        $lblFooterHint.AutoSize = $false
        $lblFooterHint.Dock = [System.Windows.Forms.DockStyle]::Fill
        $lblFooterHint.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
        $lblFooterHint.Font = $hintFont
        $lblFooterHint.ForeColor = $palette.Muted
        $lblFooterHint.BackColor = $palette.Footer
        $lblFooterHint.Margin = [System.Windows.Forms.Padding]::new(0)
        $lblFooterHint.UseMnemonic = $false
        $lblFooterHint.TabIndex = 0

        $btnCancel = New-SecondaryButton -Palette $palette -Text 'Cancel'
        $btnCancel.Size = [System.Drawing.Size]::new(96, 36)
        $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $btnCancel.Margin = [System.Windows.Forms.Padding]::new(8, 0, 0, 0)
        $btnCancel.Anchor = [System.Windows.Forms.AnchorStyles]::None
        $btnCancel.TabIndex = 1

        $saveText = 'Save settings'
        if ($FirstRun) {
            $saveText = 'Finish setup'
        }
        $btnSave = New-PrimaryButton -Palette $palette -Text $saveText -Font $primaryButtonFont
        $btnSave.Margin = [System.Windows.Forms.Padding]::new(10, 0, 0, 0)
        $btnSave.Anchor = [System.Windows.Forms.AnchorStyles]::None
        $btnSave.TabIndex = 2

        [void]$footerLayout.Controls.Add($lblFooterHint, 0, 0)
        [void]$footerLayout.Controls.Add($btnCancel, 1, 0)
        [void]$footerLayout.Controls.Add($btnSave, 2, 0)
        [void]$footerPanel.Controls.Add($footerLayout)

        $form.AcceptButton = $btnSave
        $form.CancelButton = $btnCancel

        $bodyPanel = New-Object System.Windows.Forms.Panel
        $bodyPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $bodyPanel.AutoScroll = $true
        $bodyPanel.BackColor = $palette.Surface
        $bodyPanel.Padding = [System.Windows.Forms.Padding]::new(20, 18, 20, 18)
        $bodyPanel.TabIndex = 0

        $bodyLayout = New-Object System.Windows.Forms.TableLayoutPanel
        $bodyLayout.Dock = [System.Windows.Forms.DockStyle]::Top
        $bodyLayout.AutoSize = $true
        $bodyLayout.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $bodyLayout.ColumnCount = 1
        $bodyLayout.RowCount = 0
        $bodyLayout.BackColor = $palette.Surface
        $bodyLayout.TabStop = $false
        [void]$bodyLayout.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$bodyPanel.Controls.Add($bodyLayout)

        # Backup section card.
        $cardBackup = New-SettingsCard -Palette $palette -Title 'Backup' -TitleFont $sectionFont
        $cardBackup.TabIndex = 0

        $txtSource = New-SettingsTextBox -Palette $palette -Text ([string]$Config.SourcePath) -Font $inputFont
        $txtSource.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
        $txtSource.AccessibleName = 'Backup folder path'
        $txtSource.TabIndex = 0
        $ui.TxtSource = $txtSource

        $btnBrowse = New-SecondaryButton -Palette $palette -Text 'Browse...'
        $btnBrowse.Margin = [System.Windows.Forms.Padding]::new(8, 0, 0, 0)
        $btnBrowse.TabIndex = 1
        $btnBrowse.AccessibleName = 'Browse for backup folder'

        $sourcePanel = New-Object System.Windows.Forms.TableLayoutPanel
        $sourcePanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $sourcePanel.AutoSize = $true
        $sourcePanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $sourcePanel.ColumnCount = 2
        $sourcePanel.RowCount = 1
        $sourcePanel.BackColor = $palette.Card
        $sourcePanel.Margin = [System.Windows.Forms.Padding]::new(0)
        $sourcePanel.TabStop = $false
        [void]$sourcePanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$sourcePanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$sourcePanel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$sourcePanel.Controls.Add($txtSource, 0, 0)
        [void]$sourcePanel.Controls.Add($btnBrowse, 1, 0)

        $rowSource = New-FieldRow -Palette $palette -LabelText 'Backup folder' -Control $sourcePanel
        $rowSource.TabIndex = 1
        Add-CardRow -Card $cardBackup -Control $rowSource

        $txtBucket = New-SettingsTextBox -Palette $palette -Text ([string]$Config.BucketUri) -Font $inputFont
        $txtBucket.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtBucket.AccessibleName = 'Cloud Storage bucket URI'
        $txtBucket.TabIndex = 0
        $ui.TxtBucket = $txtBucket

        $lblBucketHint = New-Object System.Windows.Forms.Label
        $lblBucketHint.Text = 'The backup folder name is used as the company folder in the bucket.'
        $lblBucketHint.AutoSize = $true
        $lblBucketHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblBucketHint.Font = $hintFont
        $lblBucketHint.ForeColor = $palette.Muted
        $lblBucketHint.BackColor = $palette.Card
        $lblBucketHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblBucketHint.UseMnemonic = $false

        $bucketStack = New-Object System.Windows.Forms.TableLayoutPanel
        $bucketStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $bucketStack.AutoSize = $true
        $bucketStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $bucketStack.ColumnCount = 1
        $bucketStack.RowCount = 2
        $bucketStack.BackColor = $palette.Card
        $bucketStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $bucketStack.TabStop = $false
        [void]$bucketStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$bucketStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$bucketStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$bucketStack.Controls.Add($txtBucket, 0, 0)
        [void]$bucketStack.Controls.Add($lblBucketHint, 0, 1)

        $rowBucket = New-FieldRow -Palette $palette -LabelText 'GCS bucket URI' -Control $bucketStack
        $rowBucket.TabIndex = 2
        Add-CardRow -Card $cardBackup -Control $rowBucket

        $calloutPanel = New-Object System.Windows.Forms.TableLayoutPanel
        $calloutPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $calloutPanel.AutoSize = $true
        $calloutPanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $calloutPanel.ColumnCount = 1
        $calloutPanel.RowCount = 1
        $calloutPanel.BackColor = $palette.CalloutBack
        $calloutPanel.Padding = [System.Windows.Forms.Padding]::new(18, 10, 12, 10)
        $calloutPanel.Margin = [System.Windows.Forms.Padding]::new(0, 0, 0, 12)
        $calloutPanel.TabStop = $false
        [void]$calloutPanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$calloutPanel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        $calloutPanel.Add_Paint({
            param($sender, $e)
            $isHc = [System.Windows.Forms.SystemInformation]::HighContrast
            if ($isHc) {
                $barColor = [System.Drawing.SystemColors]::Highlight
            }
            else {
                $barColor = [System.Drawing.ColorTranslator]::FromHtml('#2563EB')
            }
            $brush = [System.Drawing.SolidBrush]::new($barColor)
            try {
                $e.Graphics.FillRectangle($brush, 0, 0, 4, $sender.Height)
            }
            finally {
                $brush.Dispose()
            }
        })

        $lblDestination = New-Object System.Windows.Forms.Label
        $lblDestination.AutoSize = $true
        $lblDestination.MaximumSize = [System.Drawing.Size]::new(520, 0)
        $lblDestination.Font = $calloutFont
        $lblDestination.ForeColor = $palette.CalloutText
        $lblDestination.BackColor = $palette.CalloutBack
        $lblDestination.Margin = [System.Windows.Forms.Padding]::new(0)
        $lblDestination.UseMnemonic = $false
        $lblDestination.AccessibleName = 'Upload destination preview'
        $ui.LblDestination = $lblDestination
        [void]$calloutPanel.Controls.Add($lblDestination, 0, 0)
        Update-DestinationLabel -Ui $ui
        $calloutPanel.TabIndex = 3
        Add-CardRow -Card $cardBackup -Control $calloutPanel

        $txtServiceAccount = New-SettingsTextBox -Palette $palette -Text ([string]$Config.ServiceAccountJson) -Font $inputFont
        $txtServiceAccount.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
        $txtServiceAccount.AccessibleName = 'Google Cloud credentials JSON file path'
        $txtServiceAccount.TabIndex = 0
        $ui.TxtServiceAccount = $txtServiceAccount

        $btnBrowseServiceAccount = New-SecondaryButton -Palette $palette -Text 'Browse...'
        $btnBrowseServiceAccount.Margin = [System.Windows.Forms.Padding]::new(8, 0, 0, 0)
        $btnBrowseServiceAccount.TabIndex = 1
        $btnBrowseServiceAccount.AccessibleName = 'Browse for Google Cloud credentials JSON file'

        $serviceAccountPanel = New-Object System.Windows.Forms.TableLayoutPanel
        $serviceAccountPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
        $serviceAccountPanel.AutoSize = $true
        $serviceAccountPanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $serviceAccountPanel.ColumnCount = 2
        $serviceAccountPanel.RowCount = 1
        $serviceAccountPanel.BackColor = $palette.Card
        $serviceAccountPanel.Margin = [System.Windows.Forms.Padding]::new(0)
        $serviceAccountPanel.TabStop = $false
        [void]$serviceAccountPanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$serviceAccountPanel.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$serviceAccountPanel.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$serviceAccountPanel.Controls.Add($txtServiceAccount, 0, 0)
        [void]$serviceAccountPanel.Controls.Add($btnBrowseServiceAccount, 1, 0)

        $lblServiceAccountHint = New-Object System.Windows.Forms.Label
        $lblServiceAccountHint.Text = 'Optional. Service account key or gcloud ADC file. Leave blank to use gcloud Application Default Credentials or the Compute Engine metadata server.'
        $lblServiceAccountHint.AutoSize = $true
        $lblServiceAccountHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblServiceAccountHint.Font = $hintFont
        $lblServiceAccountHint.ForeColor = $palette.Muted
        $lblServiceAccountHint.BackColor = $palette.Card
        $lblServiceAccountHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblServiceAccountHint.UseMnemonic = $false

        $credentialsStack = New-Object System.Windows.Forms.TableLayoutPanel
        $credentialsStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $credentialsStack.AutoSize = $true
        $credentialsStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $credentialsStack.ColumnCount = 1
        $credentialsStack.RowCount = 2
        $credentialsStack.BackColor = $palette.Card
        $credentialsStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $credentialsStack.TabStop = $false
        [void]$credentialsStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$credentialsStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$credentialsStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$credentialsStack.Controls.Add($serviceAccountPanel, 0, 0)
        [void]$credentialsStack.Controls.Add($lblServiceAccountHint, 0, 1)

        $rowCredentials = New-FieldRow -Palette $palette -LabelText 'Google Cloud credentials JSON' -Control $credentialsStack
        $rowCredentials.Margin = [System.Windows.Forms.Padding]::new(0)
        $rowCredentials.TabIndex = 4
        Add-CardRow -Card $cardBackup -Control $rowCredentials

        $txtSource.Add_TextChanged({ Update-DestinationLabel -Ui $script:SettingsUi })
        $txtBucket.Add_TextChanged({ Update-DestinationLabel -Ui $script:SettingsUi })
        Add-CardRow -Card $bodyLayout -Control $cardBackup

        # Schedule section card.
        $cardSchedule = New-SettingsCard -Palette $palette -Title 'Schedule' -TitleFont $sectionFont
        $cardSchedule.TabIndex = 1

        $numInterval = New-NumberBox -Value $Config.SyncIntervalMinutes -Minimum 1 -Maximum 1440
        $numInterval.Font = $inputFont
        $numInterval.AccessibleName = 'Check interval in minutes'
        $ui.NumInterval = $numInterval
        $rowInterval = New-FieldRow -Palette $palette -LabelText 'Check interval (minutes)' -Control $numInterval
        $rowInterval.TabIndex = 1
        Add-CardRow -Card $cardSchedule -Control $rowInterval

        $numStable = New-NumberBox -Value $Config.StableMinutes -Minimum 0 -Maximum 1440
        $numStable.Font = $inputFont
        $numStable.AccessibleName = 'Stability wait in minutes'
        $ui.NumStable = $numStable
        $rowStable = New-FieldRow -Palette $palette -LabelText 'Wait for stable backup (minutes)' -Control $numStable
        $rowStable.TabIndex = 2
        Add-CardRow -Card $cardSchedule -Control $rowStable

        $chkStartup = New-Object System.Windows.Forms.CheckBox
        $chkStartup.Text = 'Start Tally Backup automatically when I sign in to Windows'
        $chkStartup.AutoSize = $true
        $chkStartup.Checked = [bool]$Config.StartWithWindows
        $chkStartup.ForeColor = $palette.Text
        $chkStartup.BackColor = $palette.Card
        $chkStartup.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 6)
        $chkStartup.UseMnemonic = $false
        $chkStartup.AccessibleName = 'Start Tally Backup automatically when signing in to Windows'
        $chkStartup.TabIndex = 3
        $ui.ChkStartup = $chkStartup
        Add-CardRow -Card $cardSchedule -Control $chkStartup

        $chkRunNow = New-Object System.Windows.Forms.CheckBox
        $chkRunNow.Text = 'Run a backup immediately after saving'
        $chkRunNow.AutoSize = $true
        $chkRunNow.Checked = [bool]$FirstRun
        $chkRunNow.ForeColor = $palette.Text
        $chkRunNow.BackColor = $palette.Card
        $chkRunNow.Margin = [System.Windows.Forms.Padding]::new(0, 4, 0, 0)
        $chkRunNow.UseMnemonic = $false
        $chkRunNow.AccessibleName = 'Run a backup immediately after saving'
        $chkRunNow.TabIndex = 4
        $ui.ChkRunNow = $chkRunNow
        Add-CardRow -Card $cardSchedule -Control $chkRunNow

        Add-CardRow -Card $bodyLayout -Control $cardSchedule

        # Notifications section card.
        $cardNotifications = New-SettingsCard -Palette $palette -Title 'Notifications' -TitleFont $sectionFont
        $cardNotifications.TabIndex = 2

        $chkNotify = New-Object System.Windows.Forms.CheckBox
        $chkNotify.Text = 'Show a desktop notification when a backup fails'
        $chkNotify.AutoSize = $true
        $chkNotify.Checked = [bool]$Config.ShowNotifications
        $chkNotify.ForeColor = $palette.Text
        $chkNotify.BackColor = $palette.Card
        $chkNotify.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 0)
        $chkNotify.UseMnemonic = $false
        $chkNotify.AccessibleName = 'Show a desktop notification when a backup fails'
        $chkNotify.TabIndex = 0
        $ui.ChkNotify = $chkNotify

        $lblNotifyHint = New-Object System.Windows.Forms.Label
        $lblNotifyHint.Text = 'Alerts are shown only for failures. Successful backups update the tray icon silently, and clicking an alert opens the log.'
        $lblNotifyHint.AutoSize = $true
        $lblNotifyHint.MaximumSize = [System.Drawing.Size]::new(520, 0)
        $lblNotifyHint.Font = $hintFont
        $lblNotifyHint.ForeColor = $palette.Muted
        $lblNotifyHint.BackColor = $palette.Card
        $lblNotifyHint.Margin = [System.Windows.Forms.Padding]::new(0, 6, 0, 0)
        $lblNotifyHint.UseMnemonic = $false

        $notifyStack = New-Object System.Windows.Forms.TableLayoutPanel
        $notifyStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $notifyStack.AutoSize = $true
        $notifyStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $notifyStack.ColumnCount = 1
        $notifyStack.RowCount = 2
        $notifyStack.BackColor = $palette.Card
        $notifyStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $notifyStack.TabStop = $false
        [void]$notifyStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$notifyStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$notifyStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$notifyStack.Controls.Add($chkNotify, 0, 0)
        [void]$notifyStack.Controls.Add($lblNotifyHint, 0, 1)

        Add-CardRow -Card $cardNotifications -Control $notifyStack
        Add-CardRow -Card $bodyLayout -Control $cardNotifications

        # Cloud logging section card.
        $cardCloudLogging = New-SettingsCard -Palette $palette -Title 'Cloud logging' -TitleFont $sectionFont
        $cardCloudLogging.TabIndex = 3

        $chkCloudLogging = New-Object System.Windows.Forms.CheckBox
        $chkCloudLogging.Text = 'Send sync logs to Google Cloud Logging'
        $chkCloudLogging.AutoSize = $true
        $chkCloudLogging.Checked = [bool]$Config.CloudLoggingEnabled
        $chkCloudLogging.ForeColor = $palette.Text
        $chkCloudLogging.BackColor = $palette.Card
        $chkCloudLogging.Margin = [System.Windows.Forms.Padding]::new(0, 2, 0, 6)
        $chkCloudLogging.UseMnemonic = $false
        $chkCloudLogging.AccessibleName = 'Send sync logs to Google Cloud Logging'
        $chkCloudLogging.TabIndex = 1
        $ui.ChkCloudLogging = $chkCloudLogging
        Add-CardRow -Card $cardCloudLogging -Control $chkCloudLogging

        $txtGcpProjectId = New-SettingsTextBox -Palette $palette -Text ([string]$Config.GcpProjectId) -Font $inputFont
        $txtGcpProjectId.Dock = [System.Windows.Forms.DockStyle]::Fill
        $txtGcpProjectId.AccessibleName = 'Google Cloud project ID for Cloud Logging'
        $txtGcpProjectId.TabIndex = 0
        $ui.TxtGcpProjectId = $txtGcpProjectId

        $lblGcpProjectIdHint = New-Object System.Windows.Forms.Label
        $lblGcpProjectIdHint.Text = 'Optional. Read from the service account key when blank. Required for Cloud Logging with ADC unless quota_project_id is set.'
        $lblGcpProjectIdHint.AutoSize = $true
        $lblGcpProjectIdHint.MaximumSize = [System.Drawing.Size]::new(350, 0)
        $lblGcpProjectIdHint.Font = $hintFont
        $lblGcpProjectIdHint.ForeColor = $palette.Muted
        $lblGcpProjectIdHint.BackColor = $palette.Card
        $lblGcpProjectIdHint.Margin = [System.Windows.Forms.Padding]::new(0, 5, 0, 0)
        $lblGcpProjectIdHint.UseMnemonic = $false

        $projectIdStack = New-Object System.Windows.Forms.TableLayoutPanel
        $projectIdStack.Dock = [System.Windows.Forms.DockStyle]::Fill
        $projectIdStack.AutoSize = $true
        $projectIdStack.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $projectIdStack.ColumnCount = 1
        $projectIdStack.RowCount = 2
        $projectIdStack.BackColor = $palette.Card
        $projectIdStack.Margin = [System.Windows.Forms.Padding]::new(0)
        $projectIdStack.TabStop = $false
        [void]$projectIdStack.ColumnStyles.Add([System.Windows.Forms.ColumnStyle]::new([System.Windows.Forms.SizeType]::Percent, 100))
        [void]$projectIdStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$projectIdStack.RowStyles.Add([System.Windows.Forms.RowStyle]::new([System.Windows.Forms.SizeType]::AutoSize))
        [void]$projectIdStack.Controls.Add($txtGcpProjectId, 0, 0)
        [void]$projectIdStack.Controls.Add($lblGcpProjectIdHint, 0, 1)

        $rowGcpProjectId = New-FieldRow -Palette $palette -LabelText 'GCP project ID' -Control $projectIdStack
        $rowGcpProjectId.TabIndex = 2
        Add-CardRow -Card $cardCloudLogging -Control $rowGcpProjectId

        Add-CardRow -Card $bodyLayout -Control $cardCloudLogging

        $tips = New-Object System.Windows.Forms.ToolTip
        $tips.SetToolTip($txtSource, 'Folder containing the completed Tally backup files. Its name is used as the company folder.')
        $tips.SetToolTip($txtBucket, 'Cloud Storage bucket. The backup folder name is normalised and appended automatically, e.g. gs://langhar-tally-backup/acme-co.')
        $tips.SetToolTip($txtServiceAccount, 'Optional path to a service account key or gcloud ADC JSON file. Leave blank to use gcloud Application Default Credentials or the Compute Engine metadata server. The identity needs Storage Object Admin access to the bucket.')
        $tips.SetToolTip($numStable, 'The sync waits until no file in the backup folder has changed for this many minutes.')
        $tips.SetToolTip($numInterval, 'How often Tally Backup checks the backup folder for new completed backups.')
        $tips.SetToolTip($chkStartup, 'Start Tally Backup automatically when you sign in to Windows.')
        $tips.SetToolTip($chkNotify, 'Show a desktop notification when a backup fails. Clicking the notification opens the log.')
        $tips.SetToolTip($chkRunNow, 'Start a backup sync right after saving these settings.')
        $tips.SetToolTip($btnBrowse, 'Select the folder that contains the completed Tally backup files.')
        $tips.SetToolTip($btnBrowseServiceAccount, 'Select a Google Cloud service account key or gcloud ADC JSON file.')
        $tips.SetToolTip($chkCloudLogging, 'Write each sync run to Google Cloud Logging under the "tally-backup" log. Requires the Logs Writer role (roles/logging.logWriter).')
        $tips.SetToolTip($txtGcpProjectId, 'Google Cloud project ID used for Cloud Logging. Leave blank to read it from the service account key or ADC quota project.')

        [void]$form.Controls.Add($bodyPanel)
        [void]$form.Controls.Add($headerPanel)
        [void]$form.Controls.Add($footerPanel)

        $script:SettingsUi = $ui

        $btnBrowse.Add_Click({
            $currentUi = $script:SettingsUi
            if (-not $currentUi) { return }
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = 'Select the completed Tally backup folder'
            $dialog.ShowNewFolderButton = $false
            if ($currentUi.TxtSource.Text -and (Test-Path -LiteralPath $currentUi.TxtSource.Text -PathType Container)) {
                $dialog.SelectedPath = $currentUi.TxtSource.Text
            }
            try {
                if ($dialog.ShowDialog($currentUi.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
                    $currentUi.TxtSource.Text = $dialog.SelectedPath
                }
            }
            finally {
                $dialog.Dispose()
            }
        })

        $btnBrowseServiceAccount.Add_Click({
            $currentUi = $script:SettingsUi
            if (-not $currentUi) { return }
            $dialog = New-Object System.Windows.Forms.OpenFileDialog
            $dialog.Title = 'Select a Google Cloud credentials JSON file'
            $dialog.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
            $dialog.CheckFileExists = $true
            if ($currentUi.TxtServiceAccount.Text -and (Test-Path -LiteralPath $currentUi.TxtServiceAccount.Text -PathType Leaf)) {
                $dialog.InitialDirectory = Split-Path -Parent $currentUi.TxtServiceAccount.Text
                $dialog.FileName = Split-Path -Leaf $currentUi.TxtServiceAccount.Text
            }
            try {
                if ($dialog.ShowDialog($currentUi.Form) -eq [System.Windows.Forms.DialogResult]::OK) {
                    $currentUi.TxtServiceAccount.Text = $dialog.FileName
                }
            }
            finally {
                $dialog.Dispose()
            }
        })

        $btnSave.Add_Click({
            $currentUi = $script:SettingsUi
            if (-not $currentUi) { return }
            $dialogForm = $currentUi.Form
            $sourceText = $currentUi.TxtSource.Text.Trim()
            $bucketText = $currentUi.TxtBucket.Text.Trim().TrimEnd('/')
            $serviceAccountText = $currentUi.TxtServiceAccount.Text.Trim()
            $projectIdText = $currentUi.TxtGcpProjectId.Text.Trim()

            if (-not $sourceText) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter the backup folder path.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if ($bucketText -notmatch '^gs://[^/]+(/.*)?$') {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter a Cloud Storage URI like gs://langhar-tally-backup. The backup folder name is added as the company folder automatically.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtBucket.Focus()
                return
            }
            if ($projectIdText -and $projectIdText -notmatch '^[A-Za-z0-9][A-Za-z0-9.:-]*$') {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'Enter a Google Cloud project ID like my-project-123, or leave it blank to read it from the credentials.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtGcpProjectId.Focus()
                return
            }
            $fullServiceAccount = ''
            if (-not $serviceAccountText) {
                if (-not ((Get-ConfiguredCredentialStatus -IgnoreConfig -Synchronous).Ready)) {
                    $answer = [System.Windows.Forms.MessageBox]::Show($dialogForm, "No Google Cloud credentials were found on this computer.`n`nRun 'gcloud auth application-default login' in a command prompt, or select a credentials JSON file instead.`n`nSave settings anyway?", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
                    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                        $currentUi.TxtServiceAccount.Focus()
                        return
                    }
                }
            }
            else {
                try {
                    $fullServiceAccount = Get-FullPath -Path $serviceAccountText
                }
                catch {
                    [System.Windows.Forms.MessageBox]::Show($dialogForm, "The credentials JSON path is not valid:`n`n$serviceAccountText", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                    $currentUi.TxtServiceAccount.Focus()
                    return
                }
                if (-not (Test-Path -LiteralPath $fullServiceAccount -PathType Leaf)) {
                    [System.Windows.Forms.MessageBox]::Show($dialogForm, "The credentials JSON file was not found:`n`n$fullServiceAccount", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                    $currentUi.TxtServiceAccount.Focus()
                    return
                }
                $serviceAccountValid = $false
                $serviceAccountError = ''
                try {
                    $null = Read-GoogleCredential -Path $fullServiceAccount
                    $serviceAccountValid = $true
                }
                catch {
                    $serviceAccountError = $_.Exception.Message
                }
                if (-not $serviceAccountValid) {
                    [System.Windows.Forms.MessageBox]::Show($dialogForm, "The selected file is not a supported Google Cloud credentials file.`n`n$serviceAccountError`n`nChoose a service account key (client_email and private_key) or a gcloud Application Default Credentials file (client_id, client_secret, and refresh_token).", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                    $currentUi.TxtServiceAccount.Focus()
                    return
                }
            }

            try {
                $fullSource = Get-FullPath -Path $sourceText
                $logIsInsideSource = Test-PathIsWithin -Path $script:LogPath -ParentPath $fullSource
                $stateIsInsideSource = Test-PathIsWithin -Path $script:StatePath -ParentPath $fullSource
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "The backup folder path is not valid:`n`n$sourceText", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if (-not (Get-CompanySegmentFromSourcePath -Path $fullSource)) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'The backup folder name is used as the company name in the GCS path, but it has no usable letters or digits. Use a folder whose name identifies the company (for example Acme & Co becomes acme-co).', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if ($logIsInsideSource) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'The backup folder cannot contain the Tally Backup app folder because the log file is stored there. Choose a different folder.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if ($stateIsInsideSource) {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, 'The backup folder cannot contain the Tally Backup app folder because the sync state file is stored there. Choose a different folder.', 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                $currentUi.TxtSource.Focus()
                return
            }
            if (-not (Test-Path -LiteralPath $fullSource -PathType Container)) {
                $answer = [System.Windows.Forms.MessageBox]::Show($dialogForm, "The backup folder does not exist yet:`n`n$fullSource`n`nThe backup will fail until Tally creates it. Save anyway?", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
                if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
                    $currentUi.TxtSource.Focus()
                    return
                }
            }

            $newConfig = [pscustomobject]@{
                SourcePath          = $fullSource
                BucketUri           = $bucketText
                ServiceAccountJson  = $fullServiceAccount
                GcpProjectId        = $projectIdText
                CloudLoggingEnabled = [bool]$currentUi.ChkCloudLogging.Checked
                StableMinutes       = [int]$currentUi.NumStable.Value
                SyncIntervalMinutes = [int]$currentUi.NumInterval.Value
                StartWithWindows    = [bool]$currentUi.ChkStartup.Checked
                ShowNotifications   = [bool]$currentUi.ChkNotify.Checked
            }

            try {
                Save-Config -Config $newConfig
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "Could not save settings:`n`n$($_.Exception.Message)", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
                return
            }
            try {
                Set-StartupRegistration -ScriptPath $script:ScriptPath -ConfigPath $script:ConfigPath -Enabled $newConfig.StartWithWindows
            }
            catch {
                [System.Windows.Forms.MessageBox]::Show($dialogForm, "Settings saved, but the Windows startup setting could not be updated:`n`n$($_.Exception.Message)", 'Tally Backup Settings', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            }

            $dialogForm.Tag = [pscustomobject]@{
                Config = $newConfig
                RunNow = [bool]$currentUi.ChkRunNow.Checked
            }
            $dialogForm.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dialogForm.Close()
        })

        $dialogResult = $form.ShowDialog()
        $result = $null
        if ($dialogResult -eq [System.Windows.Forms.DialogResult]::OK -and $null -ne $form.Tag) {
            $result = $form.Tag
        }
        return $result
    }
    finally {
        $script:SettingsUi = $null
        if ($tips) {
            try { $tips.Dispose() } catch { }
        }
        if ($form) {
            try { $form.Dispose() } catch { }
        }
        foreach ($icon in @($ownedIcons)) {
            try { $icon.Dispose() } catch { }
        }
        foreach ($image in @($ownedImages)) {
            try { $image.Dispose() } catch { }
        }
        foreach ($font in @($ownedFonts)) {
            try { $font.Dispose() } catch { }
        }
    }
}

function Open-LogFromTray {
    if ($script:LogPath -and (Test-Path -LiteralPath $script:LogPath -PathType Leaf)) {
        try {
            Start-Process -FilePath $script:LogPath
            return
        }
        catch { }
    }
    [System.Windows.Forms.MessageBox]::Show(
        'No log file exists yet.',
        'Tally Backup',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
}

function Show-FailureNotification {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Message)

    if (-not $script:Config -or -not $script:Config.ShowNotifications) {
        return
    }
    if (-not $script:NotifyIcon) {
        return
    }
    $bodyText = ([string]$Message).Trim()
    if (-not $bodyText) {
        $bodyText = 'The backup failed. Open the log for details.'
    }
    if ($script:LastNotifiedFailure -eq $bodyText) {
        return
    }
    $script:LastNotifiedFailure = $bodyText
    if ($bodyText.Length -gt 255) {
        $bodyText = $bodyText.Substring(0, 252) + '...'
    }
    $script:NotifyIcon.ShowBalloonTip(6000, 'Tally Backup failed', $bodyText, [System.Windows.Forms.ToolTipIcon]::Error)
}

function Get-StatusText {
    if ($script:SyncProcess) {
        return 'Syncing...'
    }
    if ($script:Paused) {
        if ($script:LastRunAt) {
            return 'Paused (last run ' + $script:LastRunAt.ToString('HH:mm') + ')'
        }
        return 'Paused'
    }
    if ($script:LastRunAt) {
        $when = $script:LastRunAt.ToString('HH:mm')
        switch ($script:LastResultKind) {
            'ok' { return "Last sync OK at $when" }
            'cancelled' { return "Cancelled at $when" }
            'skipped' {
                $detail = [string]$script:LastResultDetail
                if ($detail -match 'already uploaded') { return "Up to date at $when" }
                if ($detail -match 'changed within') { return "Waiting for backup at $when" }
                return "Skipped at $when"
            }
            'error' {
                $detail = [string]$script:LastResultDetail
                if ($detail) {
                    if ($detail.Length -gt 36) {
                        $detail = $detail.Substring(0, 33) + '...'
                    }
                    return "Failed at $when - $detail"
                }
                return "Failed at $when"
            }
            default { return "Last run at $when" }
        }
    }
    if ($script:Config) {
        $credentialStatus = Get-ConfiguredCredentialStatus
        if (-not $credentialStatus.Ready) {
            if ($credentialStatus.Source -eq 'file') {
                return 'Credentials file not found'
            }
            return 'Google Cloud credentials not set'
        }
    }
    if ($script:Config -and $script:Config.SourcePath -and -not (Test-Path -LiteralPath $script:Config.SourcePath -PathType Container)) {
        return 'Backup folder not found'
    }
    return 'Ready'
}

function Update-TrayUi {
    if (-not $script:NotifyIcon) {
        return
    }

    $credentialReady = $true
    if ($script:Config -and -not $script:SyncProcess -and -not $script:LastRunAt) {
        try {
            $credentialReady = [bool](Get-ConfiguredCredentialStatus).Ready
        }
        catch {
            $credentialReady = $true
        }
    }

    $state = 'idle'
    if ($script:SyncProcess) {
        $state = 'running'
    }
    elseif ($script:Paused) {
        $state = 'paused'
    }
    elseif ($script:LastResultKind -eq 'error') {
        $state = 'error'
    }
    elseif ($script:LastResultKind -eq 'cancelled') {
        # A user-initiated cancel is neutral: no red error icon.
        $state = 'idle'
    }
    elseif ($script:LastRunAt) {
        $state = 'ok'
    }
    elseif (-not $credentialReady) {
        # Missing credentials on a configured installation show an error state
        # instead of blocking on first-run Setup.
        $state = 'error'
    }

    if ($script:IconCache -and $script:IconCache[$state]) {
        $script:NotifyIcon.Icon = $script:IconCache[$state].Icon
    }

    $status = Get-StatusText
    $tooltip = 'Tally Backup v{0} - {1}' -f $script:AppVersion, $status
    if (-not $script:SyncProcess -and -not $script:Paused -and $script:NextRunAt) {
        $tooltip += ' (next ' + $script:NextRunAt.ToString('HH:mm') + ')'
    }
    if ($tooltip.Length -gt 63) {
        $tooltip = $tooltip.Substring(0, 60) + '...'
    }
    $script:NotifyIcon.Text = $tooltip

    if ($script:MenuItemStatus) {
        $menuStatus = 'Status: ' + $status + ' (v' + $script:AppVersion + ')'
        if ($menuStatus.Length -gt 90) {
            $menuStatus = $menuStatus.Substring(0, 87) + '...'
        }
        $script:MenuItemStatus.Text = $menuStatus
    }
    if ($script:MenuItemRun) {
        $script:MenuItemRun.Enabled = ($null -eq $script:SyncProcess)
    }
    if ($script:MenuItemCancel) {
        $script:MenuItemCancel.Enabled = ($null -ne $script:SyncProcess)
    }
    if ($script:MenuItemPause) {
        $script:MenuItemPause.Checked = $script:Paused
        if ($script:Paused) {
            $script:MenuItemPause.Text = 'Resume scheduled sync'
        }
        else {
            $script:MenuItemPause.Text = 'Pause scheduled sync'
        }
    }
}

function Stop-SyncRun {
    param(
        [Parameter(Mandatory = $true)][string]$Detail,
        [string]$LogMessage = '',
        # 'error' for a stop the user should act on (for example the sync
        # watchdog); 'cancelled' for a user-initiated cancel, which is a
        # neutral outcome rather than a failure.
        [ValidateSet('error', 'cancelled')][string]$Kind = 'error'
    )

    $process = $script:SyncProcess
    if (-not $process) {
        return
    }
    $script:SyncProcess = $null
    $script:SyncLaunchUtc = $null
    try {
        if (-not $process.HasExited) {
            $process.Kill()
            [void]$process.WaitForExit(5000)
        }
    }
    catch { }
    try { $process.Dispose() } catch { }

    $script:LastRunAt = Get-Date
    $script:LastResultKind = $Kind
    $script:LastResultDetail = $Detail
    $intervalMinutes = 15
    if ($script:Config) {
        $intervalMinutes = [Math]::Max(1, [int]$script:Config.SyncIntervalMinutes)
    }
    $script:NextRunAt = $script:LastRunAt.AddMinutes($intervalMinutes)
    if ($LogMessage) {
        if ($Kind -eq 'error') {
            Write-LocalLogWarning $LogMessage
        }
        else {
            Write-Log $LogMessage
        }
    }
    Update-TrayUi
    if ($Kind -eq 'error') {
        Show-FailureNotification -Message $Detail
    }
}

function Cancel-SyncRun {
    if (-not $script:SyncProcess) {
        return
    }
    Stop-SyncRun -Detail 'Sync cancelled.' -LogMessage 'Running sync was cancelled from the tray menu.' -Kind 'cancelled'
}

function Start-SyncRun {
    if ($script:SyncProcess) {
        return
    }

    if (-not (Test-Path -LiteralPath $script:ScriptPath -PathType Leaf)) {
        $script:LastRunAt = Get-Date
        $script:LastResultKind = 'error'
        $script:LastResultDetail = 'Tally-Backup.ps1 was not found.'
        $script:NextRunAt = $script:LastRunAt.AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))
        Update-TrayUi
        Show-FailureNotification -Message $script:LastResultDetail
        return
    }

    $hostExe = Get-PowerShellExecutable -ForCurrentHost

    $arguments = @(
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy', 'Bypass',
        '-File', (ConvertTo-QuotedArgument $script:ScriptPath),
        '-Sync',
        '-SourcePath', (ConvertTo-QuotedArgument ([string]$script:Config.SourcePath)),
        '-BucketUri', (ConvertTo-QuotedArgument ([string]$script:Config.BucketUri))
    )
    $credentialFile = ([string]$script:Config.ServiceAccountJson).Trim()
    if ($credentialFile) {
        $arguments += @('-ServiceAccountJson', (ConvertTo-QuotedArgument $credentialFile))
    }
    $projectId = ([string]$script:Config.GcpProjectId).Trim()
    if ($projectId) {
        $arguments += @('-GcpProjectId', (ConvertTo-QuotedArgument $projectId))
    }
    if (-not [bool]$script:Config.CloudLoggingEnabled) {
        $arguments += '-NoCloudLogging'
    }
    $arguments += @(
        '-StableMinutes', [string][int]$script:Config.StableMinutes,
        '-LogPath', (ConvertTo-QuotedArgument $script:LogPath),
        '-StatePath', (ConvertTo-QuotedArgument $script:StatePath)
    )
    if ($script:ResultPath) {
        $arguments += @('-ResultPath', (ConvertTo-QuotedArgument $script:ResultPath))
        try {
            if (Test-Path -LiteralPath $script:ResultPath -PathType Leaf) {
                Remove-Item -LiteralPath $script:ResultPath -Force -ErrorAction Stop
            }
        }
        catch {
            Write-LocalLogWarning ("Could not remove stale sync result '{0}': {1}" -f $script:ResultPath, $_.Exception.Message)
        }
    }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $hostExe
    $startInfo.Arguments = ($arguments -join ' ')
    $startInfo.UseShellExecute = $false
    # Keep CreateNoWindow false so the child PowerShell inherits the tray app's
    # hidden console instead of flashing a new console window.
    $startInfo.CreateNoWindow = $false
    $startInfo.WorkingDirectory = $script:AppDir

    $script:LogOffset = Get-FileLength -Path $script:LogPath
    $script:SyncLaunchUtc = [DateTime]::UtcNow
    try {
        $script:SyncProcess = [System.Diagnostics.Process]::Start($startInfo)
        Update-TrayUi
    }
    catch {
        $script:SyncProcess = $null
        $script:LastRunAt = Get-Date
        $script:LastResultKind = 'error'
        $script:LastResultDetail = 'Could not start PowerShell: ' + $_.Exception.Message
        $script:NextRunAt = $script:LastRunAt.AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))
        Update-TrayUi
        Show-FailureNotification -Message $script:LastResultDetail
    }
}

function Get-PendingRetryAt {
    param([Parameter(Mandatory = $true)][datetime]$From)

    $intervalMinutes = 15
    if ($script:Config) {
        $intervalMinutes = [Math]::Max(1, [int]$script:Config.SyncIntervalMinutes)
    }
    # Files were still changing: retry soon instead of waiting a full interval.
    $retryMinutes = [Math]::Min(2, $intervalMinutes)
    if ($retryMinutes -lt 1) { $retryMinutes = 1 }
    return $From.AddMinutes($retryMinutes)
}

function Complete-SyncRun {
    $process = $script:SyncProcess
    if (-not $process) {
        return
    }

    try {
        if (-not $process.HasExited) {
            return
        }
        $exitCode = $process.ExitCode
    }
    catch {
        $exitCode = 1
    }

    try { $process.Dispose() } catch { }
    $script:SyncProcess = $null
    $script:LastRunAt = Get-Date
    $script:NextRunAt = $script:LastRunAt.AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))

    $lines = @(Get-NewLogLines -Path $script:LogPath -Offset $script:LogOffset)
    $cleanLines = @(
        foreach ($line in $lines) {
            $text = [string]$line -replace '^\d{4}-\d{2}-\d{2}T\S+\s+', ''
            if ($text -and $text.Trim()) {
                $text.Trim()
            }
        }
    )

    $result = $null
    if ($script:ResultPath -and (Test-Path -LiteralPath $script:ResultPath -PathType Leaf)) {
        try {
            $rawResult = Get-Content -LiteralPath $script:ResultPath -Raw -Encoding UTF8 -ErrorAction Stop
            if ($rawResult -and $rawResult.Trim()) {
                $result = $rawResult | ConvertFrom-Json -ErrorAction Stop
            }
        }
        catch {
            $result = $null
        }
    }

    # Ignore a stale result file left by an earlier run unless its timestamp is
    # at least as new as the child process launch time.
    if ($null -ne $result) {
        $resultFresh = $false
        if ($result.PSObject.Properties['TimestampUtc'] -and $result.TimestampUtc) {
            try {
                $resultTimestamp = [DateTime]::Parse([string]$result.TimestampUtc, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
                $resultUtc = $resultTimestamp.ToUniversalTime()
                if ($null -ne $script:SyncLaunchUtc) {
                    $resultFresh = ($resultUtc -ge ([DateTime]$script:SyncLaunchUtc).AddSeconds(-1))
                }
                else {
                    $resultFresh = $true
                }
            }
            catch {
                $resultFresh = $false
            }
        }
        if (-not $resultFresh) {
            $result = $null
        }
    }

    if ($null -ne $result -and $result.PSObject.Properties['Status'] -and $result.Status) {
        $resultStatus = ([string]$result.Status).ToLowerInvariant()
        $resultMessage = ''
        if ($result.PSObject.Properties['Message'] -and $result.Message) {
            $resultMessage = ([string]$result.Message).Trim()
        }
        if ($resultStatus -eq 'error') {
            $detail = ([string]$resultMessage -replace '^ERROR:\s*', '').Trim()
            if (-not $detail) {
                $errorLine = $cleanLines | Where-Object { $_ -match '^ERROR:' } | Select-Object -Last 1
                if (-not $errorLine) {
                    $errorLine = $cleanLines | Select-Object -Last 1
                }
                if ($errorLine) {
                    $detail = ([string]$errorLine -replace '^ERROR:\s*', '').Trim()
                }
            }
            if (-not $detail) {
                $detail = "Sync failed with exit code $exitCode. See the log for details."
            }
            $script:LastResultKind = 'error'
            $script:LastResultDetail = $detail
            Update-TrayUi
            Show-FailureNotification -Message $detail
            return
        }
        if ($resultStatus -eq 'success' -or $resultStatus -eq 'dry_run') {
            $script:LastResultKind = 'ok'
            if ($resultMessage) {
                $script:LastResultDetail = $resultMessage
            }
            else {
                $completedLine = $cleanLines | Where-Object { $_ -match '^Sync completed:' } | Select-Object -Last 1
                if ($completedLine) {
                    $script:LastResultDetail = [string]$completedLine
                }
                else {
                    $script:LastResultDetail = 'Sync completed.'
                }
            }
            $script:LastNotifiedFailure = $null
            Update-TrayUi
            return
        }
        if ($resultStatus -eq 'unchanged' -or $resultStatus -eq 'pending' -or $resultStatus -eq 'already_running') {
            $script:LastResultKind = 'skipped'
            if ($resultMessage) {
                $script:LastResultDetail = $resultMessage
            }
            else {
                $skippedLine = $cleanLines | Where-Object { $_ -match '^Skipped:' } | Select-Object -Last 1
                if ($skippedLine) {
                    $script:LastResultDetail = [string]$skippedLine
                }
                else {
                    $script:LastResultDetail = 'Skipped.'
                }
            }
            if ($resultStatus -eq 'pending') {
                $script:NextRunAt = Get-PendingRetryAt -From $script:LastRunAt
            }
            Update-TrayUi
            return
        }
    }

    $isErrorExit = $false
    if ($exitCode -eq 1) {
        $isErrorExit = $true
    }
    elseif ($exitCode -ne 0 -and $exitCode -ne 2 -and $exitCode -ne 3 -and $exitCode -ne 4) {
        $isErrorExit = $true
    }

    if ($isErrorExit) {
        $errorLine = $cleanLines | Where-Object { $_ -match '^ERROR:' } | Select-Object -Last 1
        if (-not $errorLine) {
            $errorLine = $cleanLines | Select-Object -Last 1
        }
        $detail = ''
        if ($errorLine) {
            $detail = ([string]$errorLine -replace '^ERROR:\s*', '').Trim()
        }
        if (-not $detail) {
            $detail = "Sync failed with exit code $exitCode. See the log for details."
        }
        $script:LastResultKind = 'error'
        $script:LastResultDetail = $detail
        Update-TrayUi
        Show-FailureNotification -Message $detail
        return
    }

    if ($exitCode -eq 2 -or $exitCode -eq 3 -or $exitCode -eq 4) {
        $skippedLine = $cleanLines | Where-Object { $_ -match '^Skipped:' } | Select-Object -Last 1
        if (-not $skippedLine) {
            if ($exitCode -eq 2) {
                $skippedLine = 'Skipped: files are still changing; waiting for the backup to finish.'
            }
            elseif ($exitCode -eq 3) {
                $skippedLine = 'Skipped: this backup snapshot was already uploaded.'
            }
            else {
                $skippedLine = 'Skipped: another sync is already running.'
            }
        }
        $script:LastResultKind = 'skipped'
        $script:LastResultDetail = [string]$skippedLine
        if ($exitCode -eq 2) {
            $script:NextRunAt = Get-PendingRetryAt -From $script:LastRunAt
        }
        Update-TrayUi
        return
    }

    $completedLine = $cleanLines | Where-Object { $_ -match '^Sync completed:' } | Select-Object -Last 1
    if ($completedLine) {
        $script:LastResultKind = 'ok'
        $script:LastResultDetail = [string]$completedLine
        $script:LastNotifiedFailure = $null
        Update-TrayUi
        return
    }

    $skippedLine = $cleanLines | Where-Object { $_ -match '^Skipped:' } | Select-Object -Last 1
    if ($skippedLine) {
        $script:LastResultKind = 'skipped'
        $script:LastResultDetail = [string]$skippedLine
        Update-TrayUi
        return
    }

    $script:LastResultKind = 'ok'
    if ($cleanLines.Count -gt 0) {
        $script:LastResultDetail = [string]$cleanLines[$cleanLines.Count - 1]
    }
    else {
        $script:LastResultDetail = 'Sync completed.'
    }
    $script:LastNotifiedFailure = $null
    Update-TrayUi
}

function Open-SettingsFromTray {
    if ($script:SettingsOpen) {
        return
    }
    $script:SettingsOpen = $true
    try {
        $result = Show-SettingsDialog -Config $script:Config
    }
    finally {
        $script:SettingsOpen = $false
    }
    if ($null -eq $result) {
        return
    }

    $script:Config = $result.Config
    Clear-CredentialStatusCache
    $script:LastNotifiedFailure = $null
    $script:NextRunAt = (Get-Date).AddMinutes([Math]::Max(1, [int]$script:Config.SyncIntervalMinutes))
    if ($result.RunNow) {
        Start-SyncRun
    }
    Update-TrayUi
}

function Exit-TrayApp {
    if ($script:Exiting) {
        return
    }

    if ($script:SyncProcess) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            "A backup sync is still running.`n`nExit anyway? The current upload may be incomplete.",
            'Tally Backup',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
            return
        }
        try {
            if (-not $script:SyncProcess.HasExited) {
                $script:SyncProcess.Kill()
            }
        }
        catch { }
        try { $script:SyncProcess.Dispose() } catch { }
        $script:SyncProcess = $null
    }

    $script:Exiting = $true
    if ($script:Timer) {
        $script:Timer.Stop()
        $script:Timer.Dispose()
        $script:Timer = $null
    }
    if ($script:NotifyIcon) {
        $script:NotifyIcon.Visible = $false
        $script:NotifyIcon.Dispose()
        $script:NotifyIcon = $null
    }
    [System.Windows.Forms.Application]::Exit()
}

function Exit-TrayForRestart {
    if ($script:SyncProcess) {
        try {
            if (-not $script:SyncProcess.HasExited) {
                $script:SyncProcess.Kill()
            }
        }
        catch { }
        try { $script:SyncProcess.Dispose() } catch { }
        $script:SyncProcess = $null
    }

    $script:Exiting = $true
    if ($script:Timer) {
        try { $script:Timer.Stop(); $script:Timer.Dispose() } catch { }
        $script:Timer = $null
    }
    Write-LocalLogWarning 'Restarting for an update: exiting the tray so the installed script can be replaced.'
    [System.Windows.Forms.Application]::Exit()
}
