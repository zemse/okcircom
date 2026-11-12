pragma circom 2.2.3;

template PublicPrivateIo() {
    signal input pa;
    signal input pb[2];
    signal input unused_pub;
    signal input sa;
    signal input sb[2];
    signal input unused_priv;
    signal output oa;
    signal output ob[2];
    oa <== pa * sa;
    ob[0] <== pb[0] * sb[0] + pa;
    ob[1] <== pb[1] * sb[1] + sa;
}

component main {public [unused_pub, pb, pa]} = PublicPrivateIo();
