pragma circom 2.2.3;

// A bus tag assigned with a signal operator.
bus Word() {
    signal w;
}

template SignalOperator() {
    signal input x;
    Word {maxbit} w;
    w.maxbit <== 4;
    w.w <== x;
}

component main = SignalOperator();
