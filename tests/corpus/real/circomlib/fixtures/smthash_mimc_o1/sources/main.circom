pragma circom 2.0.0;

include "circuits/smt/smthash_mimc.circom";

template Hashes() {
    signal input key;
    signal input value;
    signal input left;
    signal input right;
    signal output out[2];
    component h1 = SMTHash1();
    component h2 = SMTHash2();
    h1.key <== key;
    h1.value <== value;
    h2.L <== left;
    h2.R <== right;
    out[0] <== h1.out;
    out[1] <== h2.out;
}

component main = Hashes();
