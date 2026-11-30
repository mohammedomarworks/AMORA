"""Small scratch-trained CNN classifier over fixed 16 kHz log-mel windows."""

import torch
from torch import nn


class AmoraWakeWordCNN(nn.Module):
    architecture = "amora-cnn-small-v1"

    def __init__(self, channels=(8, 16, 24), dropout=0.2):
        super(AmoraWakeWordCNN, self).__init__()
        c1, c2, c3 = channels
        self.features = nn.Sequential(
            nn.Conv2d(1, c1, 3, padding=1, bias=False), nn.BatchNorm2d(c1), nn.ReLU(), nn.MaxPool2d(2),
            nn.Conv2d(c1, c2, 3, padding=1, bias=False), nn.BatchNorm2d(c2), nn.ReLU(), nn.MaxPool2d(2),
            nn.Conv2d(c2, c3, 3, padding=1, bias=False), nn.BatchNorm2d(c3), nn.ReLU(),
            nn.AdaptiveAvgPool2d((1, 1)),
        )
        self.classifier = nn.Sequential(nn.Flatten(), nn.Dropout(dropout), nn.Linear(c3, 2))

    def forward(self, log_mel):
        return self.classifier(self.features(log_mel))
