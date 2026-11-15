pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var v[3];
    v[28948022309329048855892746252171976963363056481941647379679742748393362948097 + 2] = 1;
    c <== a * v[2];
}

component main = T();
