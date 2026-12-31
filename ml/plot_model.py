from tensorflow import keras
from keras.utils import plot_model

from chessvision.model.square_classifier import build_square_classifier
from chessvision.model.u_net import load_extractor

# model = load_extractor()
model = build_square_classifier()

plot_model(model, to_file='../img/model_coord.png')