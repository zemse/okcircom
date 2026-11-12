pragma circom 2.2.3;

template PublicMix() {
    signal input visible;
    signal input hidden[2];
    signal product;
    signal output sum;
    signal output echo;
    product <== hidden[0] * hidden[1];
    sum <== product + visible;
    echo <== visible;
}

component main {public [visible]} = PublicMix();
