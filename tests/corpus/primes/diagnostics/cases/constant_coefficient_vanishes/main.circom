pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    signal d;
    d <== a * a;
    c <== d * 115792089210356248762697446949407573530086143415290314195533631308867097853951 + a;
}

component main = T();
