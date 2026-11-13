pragma circom 2.2.3;

// A bus tag assigned a value only known at witness time.
bus Word() {
    signal w;
}

template NonValid() {
    signal input x;
    Word {maxbit} w;
    w.maxbit = x;
    w.w <== x;
}

component main = NonValid();
