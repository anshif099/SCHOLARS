package com.cloudwebrtc.webrtc.audio;

import android.util.Log;

import org.webrtc.audio.JavaAudioDeviceModule;

import java.util.ArrayList;
import java.util.List;

public class PlaybackSamplesReadyCallbackAdapter
        implements JavaAudioDeviceModule.PlaybackSamplesReadyCallback {
    public PlaybackSamplesReadyCallbackAdapter() {}

    List<JavaAudioDeviceModule.PlaybackSamplesReadyCallback> callbacks = new ArrayList<>();

    public void addCallback(JavaAudioDeviceModule.PlaybackSamplesReadyCallback callback) {
        synchronized (callbacks) {
            callbacks.add(callback);
        }
    }

    public void removeCallback(JavaAudioDeviceModule.PlaybackSamplesReadyCallback callback) {
        synchronized (callbacks) {
            callbacks.remove(callback);
        }
    }

    @Override
    public void onWebRtcAudioTrackSamplesReady(JavaAudioDeviceModule.AudioSamples audioSamples) {
        JavaAudioDeviceModule.PlaybackSamplesReadyCallback[] snapshot;
        synchronized (callbacks) {
            snapshot = callbacks.toArray(
                    new JavaAudioDeviceModule.PlaybackSamplesReadyCallback[0]);
        }
        for (JavaAudioDeviceModule.PlaybackSamplesReadyCallback callback : snapshot) {
            try {
                callback.onWebRtcAudioTrackSamplesReady(audioSamples);
            } catch (RuntimeException error) {
                Log.e("PlaybackSamplesAdapter", "Recording playback callback failed", error);
            }
        }
    }
}
