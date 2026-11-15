pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var m = 28948022309329048855892746252171976963363056481941560715954676764349967630337;
    var x = 1 / m;
    c <== a * x;
}

component main = T();
