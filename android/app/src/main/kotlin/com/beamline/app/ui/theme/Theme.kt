package com.beamline.app.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

private val DarkColorScheme = darkColorScheme(
    primary = Color(0xFF4DA3FF),
    onPrimary = Color(0xFF002D5C),
    primaryContainer = Color(0xFF0D3566),
    onPrimaryContainer = Color(0xFFD9ECFF),
    secondary = Color(0xFF4DA3FF),
    onSecondary = Color(0xFF002D5C),
    secondaryContainer = Color(0xFF1D283A),
    onSecondaryContainer = Color(0xFFDCE7F7),
    tertiary = Color(0xFF3CD070),
    onTertiary = Color(0xFF003919),
    background = Color(0xFF0B0E14),
    onBackground = Color(0xFFF0F4FA),
    surface = Color(0xFF0B0E14),
    onSurface = Color(0xFFF0F4FA),
    surfaceVariant = Color(0xFF18202E),
    onSurfaceVariant = Color(0xFF98A6BC),
    surfaceContainerLow = Color(0xFF121721),
    surfaceContainer = Color(0xFF161D29),
    surfaceContainerHigh = Color(0xFF1D2635),
    surfaceContainerHighest = Color(0xFF253042),
    outlineVariant = Color(0xFF242E3F),
    errorContainer = Color(0xFF4A1D1F),
    onErrorContainer = Color(0xFFFFD6D6)
)

private val LightColorScheme = lightColorScheme(
    primary = Color(0xFF0A84FF),
    onPrimary = Color.White,
    primaryContainer = Color(0xFFE3F0FF),
    onPrimaryContainer = Color(0xFF003063),
    secondary = Color(0xFF0A84FF),
    onSecondary = Color.White,
    secondaryContainer = Color(0xFFE6EDF7),
    onSecondaryContainer = Color(0xFF142B47),
    tertiary = Color(0xFF1EA84E),
    onTertiary = Color.White,
    background = Color(0xFFF6F7F9),
    onBackground = Color(0xFF111827),
    surface = Color(0xFFF6F7F9),
    onSurface = Color(0xFF111827),
    surfaceVariant = Color(0xFFEBEEF3),
    onSurfaceVariant = Color(0xFF5D6A7E),
    surfaceContainerLow = Color.White,
    surfaceContainer = Color(0xFFF0F3F8),
    surfaceContainerHigh = Color(0xFFE7ECF3),
    surfaceContainerHighest = Color(0xFFDDE4EE),
    outlineVariant = Color(0xFFDCE2EC)
)

@Composable
fun BeamlineTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit
) {
    MaterialTheme(
        colorScheme = if (darkTheme) DarkColorScheme else LightColorScheme,
        typography = Typography,
        content = content
    )
}
