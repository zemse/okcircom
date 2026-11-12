pragma circom 2.2.3;

template Cubic() {
    signal input a;
    signal output out;
    out <== a * a * a;
}

component main = Cubic();
