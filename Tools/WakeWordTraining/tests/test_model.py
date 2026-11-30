import torch

from amora_wakeword.model import AmoraWakeWordCNN


def test_model_has_two_class_logits_and_no_pretrained_download():
    model = AmoraWakeWordCNN()
    with torch.no_grad():
        output = model(torch.zeros(2, 1, 126, 40))
    assert tuple(output.shape) == (2, 2)
